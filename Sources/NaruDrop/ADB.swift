import Foundation

let deviceRoot = "/storage/emulated/0"

struct Device: Hashable, Identifiable {
    let serial: String, state: String, model: String
    var id: String { serial }
    var ready: Bool { state == "device" }
    /// "192.168.0.5:5555" from adb connect, or "adb-<serial>-<id>._adb-tls-connect._tcp" from mDNS.
    var wireless: Bool { serial.contains(":") || serial.contains("._adb-tls-connect.") }
    /// Connected with "Switch to Wi-Fi" (`adb tcpip 5555`) rather than Android 11+ Wireless debugging.
    var tcpMode: Bool { serial.hasSuffix(":5555") }

    /// Phones on USB that just showed up or just became usable (USB debugging allowed on the phone).
    static func plugged(old: [Device], new: [Device]) -> [Device] {
        new.filter { n in !n.wireless && (n.ready || n.state == "unauthorized") && !old.contains { $0.serial == n.serial && $0.state == n.state } }
    }

    /// Phones that were usable and no longer are. Matched by model, so a phone switching between USB and Wi-Fi
    /// (one serial goes, another comes) isn't counted.
    static func unplugged(old: [Device], new: [Device]) -> [Device] {
        old.filter { o in o.ready && !new.contains { $0.ready && ($0.serial == o.serial || $0.model == o.model) } }
    }
}

/// A wireless phone seen before, so it can be reconnected after the app or the Mac restarts.
struct KnownPhone: Codable, Hashable, Identifiable {
    var model: String
    var address: String // "ip:5555" for Switch to Wi-Fi; "" for Wireless debugging, whose port changes each time
    var id: String { model }
}

enum Kind { case folder, image, video, audio, other }

/// Internal storage or an SD card on the phone.
struct PhoneVolume: Hashable {
    let path: String, total: Int64, free: Int64
    var isSD: Bool { path != deviceRoot }
}

struct RemoteFile: Identifiable, Hashable {
    let path: String, name: String, size: Int64, mtime: Date, isDir: Bool
    var id: String { path }
    var ext: String { (name as NSString).pathExtension.lowercased() }
    var kind: Kind {
        if isDir { return .folder }
        if ["jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "dng"].contains(ext) { return .image }
        if ["mp4", "mov", "mkv", "3gp", "webm", "avi", "m4v"].contains(ext) { return .video }
        if ["mp3", "m4a", "aac", "flac", "wav", "ogg", "opus"].contains(ext) { return .audio }
        return .other
    }
    var icon: String {
        switch kind {
        case .folder: return "folder.fill"
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "music.note"
        case .other: return ext == "apk" ? "shippingbox" : ext == "pdf" ? "doc.richtext" : "doc"
        }
    }
}

/// Single-quote a string for the device's /system/bin/sh.
func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

enum ADB {
    /// Where NaruDrop puts the adb it downloads when none is installed.
    static let ownTools = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/NaruDrop/platform-tools")

    // adb from Homebrew (Apple silicon / Intel), the Android SDK, or NaruDrop's own download.
    static private(set) var path: String? = find()
    static func find() -> String? {
        let candidates = [
            "/opt/homebrew/bin/adb", "/usr/local/bin/adb",
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
            ownTools.appendingPathComponent("adb").path,
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Signed by Google (Developer ID team EQHXZ8M8AV), as Google's platform-tools are.
    static func isGoogleSigned(_ file: String) -> Bool {
        spawn("/usr/bin/codesign", ["--verify", "-R=anchor apple generic and certificate leaf[subject.OU] = \"EQHXZ8M8AV\"", file],
              mergeStderr: true).code == 0
    }

    /// Downloads Google's platform-tools into `ownTools`. Returns an error message, or nil once adb is ready.
    static func install() async -> String? {
        let fm = FileManager.default
        let url = URL(string: "https://dl.google.com/android/repository/platform-tools-latest-darwin.zip")!
        guard let (file, r) = try? await URLSession.shared.download(from: url), (r as? HTTPURLResponse)?.statusCode == 200 else {
            return String(localized: "Couldn't download adb. Check the internet connection.")
        }
        let work = fm.temporaryDirectory.appendingPathComponent("NaruDrop-adb-" + UUID().uuidString)
        defer { try? fm.removeItem(at: work); try? fm.removeItem(at: file) }
        let tools = work.appendingPathComponent("platform-tools")
        guard spawn("/usr/bin/ditto", ["-x", "-k", file.path, work.path], mergeStderr: true).code == 0,
              isGoogleSigned(tools.appendingPathComponent("adb").path)
        else { return String(localized: "The downloaded adb didn't check out, so it wasn't installed.") }
        try? fm.createDirectory(at: ownTools.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: ownTools)
        do { try fm.moveItem(at: tools, to: ownTools) } catch { return error.localizedDescription }
        path = find()
        return path == nil ? String(localized: "adb not found") : nil
    }

    @discardableResult
    static func run(_ args: [String], mergeStderr: Bool = true, stoppable: Bool = false) -> (out: Data, code: Int32) {
        guard let path else { return (Data(String(localized: "adb not found").utf8), -1) }
        return spawn(path, args, mergeStderr: mergeStderr, stoppable: stoppable)
    }

    /// Like Process, but passes arguments as raw UTF-8. Process decomposes them (NFD), which turns
    /// Korean paths like "야구" into separate jamo the phone doesn't match.
    static func spawn(_ exe: String, _ args: [String], mergeStderr: Bool, stoppable: Bool = false) -> (out: Data, code: Int32) {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return (Data("pipe failed".utf8), -1) }
        var fa: posix_spawn_file_actions_t?
        var attr: posix_spawnattr_t?
        posix_spawn_file_actions_init(&fa)
        posix_spawnattr_init(&attr)
        // Don't leak other threads' pipe ends into the child, or their reads never see EOF.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fa, fds[1], 1)
        if mergeStderr { posix_spawn_file_actions_adddup2(&fa, fds[1], 2) }
        else { posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0) }
        var argv: [UnsafeMutablePointer<CChar>?] = ([exe] + args).map { strdup($0) } + [nil]
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, exe, &fa, &attr, &argv, environ)
        argv.forEach { free($0) }
        posix_spawn_file_actions_destroy(&fa)
        posix_spawnattr_destroy(&attr)
        close(fds[1])
        let reader = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        guard rc == 0 else { return (Data("spawn failed: \(String(cString: strerror(rc)))".utf8), -1) }
        if stoppable { Transfers.shared.track(pid) }
        defer { if stoppable { Transfers.shared.untrack(pid) } }
        let data = reader.readDataToEndOfFile() // read before wait: avoids pipe-full deadlock
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        return (data, status & 0x7f == 0 ? (status >> 8) & 0xff : -1)
    }

    static func text(_ args: [String], stoppable: Bool = false) -> (String, Int32) {
        let r = run(args, stoppable: stoppable)
        return (String(decoding: r.out, as: UTF8.self), r.code)
    }

    static func shell(_ serial: String, _ cmd: String) -> (String, Int32) { text(["-s", serial, "shell", cmd]) }

    /// The phone's clock in Unix seconds (MediaStore times are on this clock, not the Mac's).
    static func phoneTime(_ serial: String) -> Int? {
        let (out, code) = shell(serial, "date +%s")
        return code == 0 ? Int(out.trimmingCharacters(in: .whitespacesAndNewlines)) : nil
    }

    struct NewMedia: Equatable { let id: Int, added: Int, name: String }

    /// Photos and videos MediaStore added after `since` (phone clock), oldest first; nil if the phone didn't answer.
    /// Items still being saved (is_pending) are left for the next look.
    static func newMedia(_ serial: String, since: Int) -> [NewMedia]? {
        let q = "content query --uri content://media/external/file --projection _id:date_added:_display_name --where "
        var (out, code) = shell(serial, q + "\"media_type IN (1,3) AND is_pending=0 AND date_added>\(since)\"")
        if out.contains("is_pending") { (out, code) = shell(serial, q + "\"media_type IN (1,3) AND date_added>\(since)\"") } // Android 9 and older
        guard code == 0, !out.contains("Error"), !out.contains("Exception") else { return nil }
        return parseNewMedia(out)
    }

    /// "Row: 0 _id=812, date_added=1766130000, _display_name=20261219_101500.jpg" (names may hold ", ").
    static func parseNewMedia(_ out: String) -> [NewMedia] {
        out.split(separator: "\n").compactMap { line -> NewMedia? in
            guard let i = line.range(of: "_id="), let a = line.range(of: ", date_added="), let n = line.range(of: ", _display_name="),
                  let id = Int(line[i.upperBound..<a.lowerBound]), let added = Int(line[a.upperBound..<n.lowerBound]) else { return nil }
            let name = String(line[n.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty || name == "NULL" ? nil : NewMedia(id: id, added: added, name: name)
        }.sorted { ($0.added, $0.id) < ($1.added, $1.id) }
    }

    // File operations: each returns an error message, or nil on success.

    /// `size` is the bytes coming (nil asks the phone), for the progress bar.
    static func pull(_ serial: String, _ remote: String, toDir local: String, size: Int64? = nil) -> String? {
        let dest = URL(fileURLWithPath: local).appendingPathComponent((remote as NSString).lastPathComponent)
        if Transfers.shared.cancelled { return Transfers.cancelMessage }
        let r = Transfers.shared.file(size ?? self.size(serial, remote), measure: { Transfers.localSize(dest) }) {
            text(["-s", serial, "pull", remote, local], stoppable: true)
        }
        if r.1 != 0, Transfers.shared.cancelled { // don't leave half a file behind
            try? FileManager.default.removeItem(at: dest)
            return Transfers.cancelMessage
        }
        return r.1 == 0 ? nil : r.0
    }

    /// Bytes in a phone file, or in everything under a phone folder.
    static func size(_ serial: String, _ path: String) -> Int64 {
        shell(serial, "find \(shq(path)) -type f -exec stat -c %s {} +").0.split(separator: "\n").reduce(0) { $0 + (Int64($1) ?? 0) }
    }

    /// Uploads a file or folder into `dir`, naming everything on the phone in NFC: Finder often
    /// stores Korean names decomposed (NFD), which Android shows as separate jamo.
    static func push(_ serial: String, _ local: URL, toDir dir: String) -> String? {
        var files: [(URL, String)] = [(local, local.lastPathComponent)]
        if (try? local.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            files = []
            let base = local.deletingLastPathComponent().path + "/"
            let walker = FileManager.default.enumerator(at: local, includingPropertiesForKeys: [.isRegularFileKey])
            while let u = walker?.nextObject() as? URL {
                if (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    files.append((u, String(u.path.dropFirst(base.count))))
                }
            }
            // shortcut: empty subfolders aren't recreated on the phone; add mkdir if anyone needs them.
        }
        for (file, rel) in files {
            if Transfers.shared.cancelled { return Transfers.cancelMessage }
            let remote = dir + "/" + rel.precomposedStringWithCanonicalMapping
            let r = Transfers.shared.file(Transfers.localSize(file), measure: { Int64(shell(serial, "stat -c %s \(shq(remote))").0.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 }) {
                text(["-s", serial, "push", file.path, remote], stoppable: true)
            }
            if r.1 != 0, Transfers.shared.cancelled { // only the half-sent file goes; finished ones and anything already there stay
                _ = shell(serial, "rm -f \(shq(remote))")
                return Transfers.cancelMessage
            }
            if r.1 != 0 { return r.0 }
        }
        // Make new media show up in MediaStore (gallery apps, video thumbnails).
        let top = dir + "/" + local.lastPathComponent.precomposedStringWithCanonicalMapping
        _ = shell(serial, "content call --uri content://media --method scan_file --arg \(shq(top)) >/dev/null 2>&1")
        return nil
    }

    static func remove(_ serial: String, _ paths: [String]) -> String? {
        for start in stride(from: 0, to: paths.count, by: 100) { // keeps the command line short
            let r = shell(serial, "rm -rf " + paths[start..<min(start + 100, paths.count)].map(shq).joined(separator: " "))
            if r.1 != 0 { return r.0 }
        }
        return nil
    }

    /// Renames in place, refusing a name that's already taken instead of overwriting it.
    static func rename(_ serial: String, _ path: String, to name: String) -> String? {
        let dest = (path as NSString).deletingLastPathComponent + "/" + name
        // Phone storage ignores case, so "a.jpg" -> "A.JPG" would look taken: go through a temporary name.
        let cmd = path.lowercased() == dest.lowercased()
            ? "mv \(shq(path)) \(shq(path + ".narudrop-rename")) && mv \(shq(path + ".narudrop-rename")) \(shq(dest))"
            : "if [ -e \(shq(dest)) ]; then echo NARUDROP_EXISTS; else mv \(shq(path)) \(shq(dest)); fi"
        let r = shell(serial, cmd)
        if r.0.contains("NARUDROP_EXISTS") { return String(localized: "“\(name)” already exists in this folder.") }
        if r.1 != 0 { return r.0 }
        for p in [path, dest] { // so the gallery forgets the old name and finds the new one
            _ = shell(serial, "content call --uri content://media --method scan_file --arg \(shq(p)) >/dev/null 2>&1")
        }
        return nil
    }

    /// Copies (keeping dates) or moves phone items to new paths on the phone; each `to` must not exist yet.
    // shortcut: no progress bar or Stop for copies inside the phone; add them if big in-phone copies get common.
    static func copy(_ serial: String, _ pairs: [(from: String, to: String)], move: Bool) -> String? {
        if move { // same storage: mv only renames, so it's instant and needs no progress bar
            for p in pairs {
                let r = shell(serial, "mv \(shq(p.from)) \(shq(p.to))")
                if r.1 != 0 { return r.0 }
            }
            return nil
        }
        // Sizes from du on both ends, so a folder's progress is measured in the same units it's announced in.
        let du = { (paths: [String]) in shell(serial, "du -sk -- " + paths.map(shq).joined(separator: " ") + " 2>/dev/null | cut -f1").0
            .split(separator: "\n").map { (Int64($0) ?? 0) * 1024 } }
        let sizes = du(pairs.map(\.from))
        let t = Transfers.shared
        return t.batch(sizes.reduce(0, +)) {
            for (i, p) in pairs.enumerated() {
                if t.cancelled { return Transfers.cancelMessage }
                let r = t.file(i < sizes.count ? sizes[i] : 0, measure: { du([p.to]).first ?? 0 }) {
                    text(["-s", serial, "shell", "cp -r --preserve=t \(shq(p.from)) \(shq(p.to))"], stoppable: true)
                }
                if r.1 != 0 || t.cancelled {
                    if t.cancelled { _ = shell(serial, "rm -rf \(shq(p.to))"); return Transfers.cancelMessage } // only the half-made copy
                    return r.0
                }
                // A new copy needs adding to the gallery.
                _ = shell(serial, "content call --uri content://media --method scan_file --arg \(shq(p.to)) >/dev/null 2>&1")
            }
            return nil
        }
    }

    /// Photos and videos anywhere under `dir`, skipping hidden folders.
    static func media(_ serial: String, under dir: String) -> [RemoteFile] {
        let cmd = "cd \(shq(dir)) && find . -path '*/.*' -prune -o -type f -exec stat -c '%s|%Y|%F|%n' {} +"
        return parseStat(shell(serial, cmd).0, dir: dir)
            .map { RemoteFile(path: $0.path, name: ($0.name as NSString).lastPathComponent, size: $0.size, mtime: $0.mtime, isDir: false) }
            .filter { $0.kind == .image || $0.kind == .video }
    }

    /// The phone's storage (internal, then any SD card) with its size and free space in bytes.
    static func volumes(_ serial: String) -> [PhoneVolume] {
        parseVolumes(shell(serial, "for v in /storage/*; do case \"$v\" in */self) continue;; esac; d=$v; "
            + "[ \"$v\" = /storage/emulated ] && d=$v/0; [ -r \"$d\" ] || continue; set -- $(df -k \"$d\" | tail -1); echo \"$d|$2|$4\"; done").0)
    }

    static func parseVolumes(_ out: String) -> [PhoneVolume] {
        out.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "|")
            guard f.count == 3, f[0].hasPrefix("/storage/"), let total = Int64(f[1]), let free = Int64(f[2]), total > 0 else { return nil }
            return PhoneVolume(path: String(f[0]), total: total * 1024, free: free * 1024)
        }
        .sorted { ($0.isSD ? 1 : 0, $0.path) < ($1.isSD ? 1 : 0, $1.path) } // internal first
    }

    static func mkdir(_ serial: String, _ path: String) -> String? {
        let r = shell(serial, "mkdir -p \(shq(path))")
        return r.1 == 0 ? nil : r.0
    }

    // Wireless debugging. adb exits 0 on some failures, so success is judged from its output.

    static func pair(_ addr: String, _ code: String) -> String? {
        let r = text(["pair", addr, code])
        return r.0.contains("Successfully paired") ? nil : r.0
    }

    static func connect(_ addr: String) -> String? {
        let r = text(["connect", addr])
        return r.0.hasPrefix("connected") || r.0.hasPrefix("already connected") ? nil : r.0
    }

    /// Wireless debugging phones come straight back over mDNS after a plain `adb disconnect` (seen within 3s),
    /// so for those Wireless debugging is turned off on the phone. TCP-mode phones stay reachable for Reconnect.
    static func disconnect(_ serial: String) {
        if !Device(serial: serial, state: "", model: "").tcpMode { _ = shell(serial, "settings put global adb_wifi_enabled 0") }
        run(["disconnect", serial])
    }

    /// The phone's own serial behind a wireless connection, to spot the same phone on USB.
    static func phoneSerial(_ serial: String) -> String? {
        if let s = phoneSerial(tlsName: serial) { return s }
        let s = shell(serial, "getprop ro.serialno").0.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    /// "adb-R3KYC03SHRV-b3nHR7._adb-tls-connect._tcp" -> "R3KYC03SHRV".
    static func phoneSerial(tlsName serial: String) -> String? {
        guard let r = serial.range(of: "._adb-tls-connect."), serial.hasPrefix("adb-") else { return nil }
        let parts = serial[serial.index(serial.startIndex, offsetBy: 4)..<r.lowerBound].split(separator: "-")
        return parts.count >= 2 ? parts.dropLast().joined(separator: "-") : nil
    }

    static func reconnect(_ p: KnownPhone) -> String? {
        if !p.address.isEmpty {
            return connect(p.address) == nil ? nil
                : String(localized: "Couldn't reach the phone. If it restarted, plug it in by USB and choose Switch to Wi-Fi again.")
        }
        // Wireless debugging: adb connects by itself once the phone advertises it; try what's advertised now too.
        if let svc = mdnsServices().first(where: { $0.type.hasPrefix("_adb-tls-connect") }), connect(svc.addr) == nil { return nil }
        return String(localized: "Turn on Wireless debugging on the phone (same Wi-Fi). It connects by itself in a few seconds.")
    }

    /// Pairs, then connects unless adb already did it on its own over mDNS.
    static func pairAndConnect(_ addr: String, _ code: String) -> String? {
        if let err = pair(addr, code) { return err }
        let host = addr.split(separator: ":").first.map(String.init) ?? addr
        for _ in 0..<5 {
            sleep(1)
            guard let svc = mdnsServices().first(where: { $0.type.hasPrefix("_adb-tls-connect") && $0.addr.hasPrefix(host + ":") })
            else { continue }
            if devices().contains(where: { $0.serial.hasPrefix(svc.name) }) { return nil }
            return connect(svc.addr)
        }
        return nil // paired; the phone shows the address to connect to
    }

    /// Restarts adb on a USB-connected phone in TCP mode and connects to it over Wi-Fi.
    static func switchToWireless(_ serial: String) -> String? {
        guard let ip = parseWlanIP(shell(serial, "ip -f inet addr show wlan0").0) else {
            return String(localized: "The phone isn't on Wi-Fi.")
        }
        let r = text(["-s", serial, "tcpip", "5555"])
        if r.1 != 0 { return r.0 }
        var err: String?
        for _ in 0..<5 { // adbd takes a moment to restart
            sleep(1)
            err = connect(ip + ":5555")
            if err == nil { return nil }
        }
        return err
    }

    static func parseWlanIP(_ out: String) -> String? {
        guard let r = out.range(of: #"inet (\d+\.\d+\.\d+\.\d+)"#, options: .regularExpression) else { return nil }
        return String(out[r].dropFirst(5))
    }

    static func mdnsServices() -> [(name: String, type: String, addr: String)] { parseMdns(text(["mdns", "services"]).0) }

    static func parseMdns(_ out: String) -> [(name: String, type: String, addr: String)] {
        out.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
            guard f.count == 3, f[1].hasPrefix("_adb") else { return nil }
            return (f[0], f[1], f[2])
        }
    }

    static func devices() -> [Device] { parseDevices(text(["devices", "-l"]).0) }

    static func parseDevices(_ out: String) -> [Device] {
        out.split(separator: "\n").compactMap { line in
            if line.hasPrefix("List of") || line.hasPrefix("*") { return nil }
            let parts = line.split(separator: " ")
            guard parts.count >= 2 else { return nil }
            let model = parts.first { $0.hasPrefix("model:") }
                .map { $0.dropFirst(6).replacingOccurrences(of: "_", with: " ") } ?? String(parts[0])
            return Device(serial: String(parts[0]), state: String(parts[1]), model: model)
        }
    }

    /// Returns files, or an error message when the directory can't be read.
    static func list(_ serial: String, _ dir: String) -> ([RemoteFile], String?) {
        let (out, _) = shell(serial, "cd \(shq(dir)) && stat -L -c '%s|%Y|%F|%n' ./* 2>/dev/null")
        let files = parseStat(out, dir: dir)
        let rest = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return (files, files.isEmpty && !rest.isEmpty ? rest : nil)
    }

    static func parseStat(_ out: String, dir: String) -> [RemoteFile] {
        let base = dir.hasSuffix("/") ? dir : dir + "/"
        return out.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false)
            guard f.count == 4, let size = Int64(f[0]), let mtime = Double(f[1]) else { return nil }
            var name = String(f[3])
            if name.hasPrefix("./") { name.removeFirst(2) }
            guard !name.isEmpty, name != "*" else { return nil }
            return RemoteFile(path: base + name, name: name, size: size,
                              mtime: Date(timeIntervalSince1970: mtime), isDir: f[2] == "directory")
        }
        .sorted { $0.isDir != $1.isDir ? $0.isDir : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Maps file path -> MediaStore thumbnail URI for images/videos directly inside `dir`.
    static func mediaIndex(_ serial: String, _ dir: String) -> [String: String] {
        // shortcut: dirs with quote/shell chars skip MediaStore; images still fall back to reading the file.
        guard !dir.contains(where: { "'\"\\$`".contains($0) }) else { return [:] }
        var map: [String: String] = [:]
        for kind in ["images", "video"] {
            let base = "content://media/external/\(kind)/media"
            let cmd = "content query --uri \(base) --projection _id:_data --where \"_data LIKE '\(dir)/%' AND _data NOT LIKE '\(dir)/%/%'\""
            map.merge(parseMediaRows(shell(serial, cmd).0, base: base)) { a, _ in a }
        }
        return map
    }

    static func parseMediaRows(_ out: String, base: String) -> [String: String] {
        var map: [String: String] = [:]
        for line in out.split(separator: "\n") {
            guard let idR = line.range(of: "_id="), let dataR = line.range(of: ", _data=") else { continue }
            let id = line[idR.upperBound..<dataR.lowerBound]
            guard !id.isEmpty, id.allSatisfy(\.isNumber) else { continue }
            map[String(line[dataR.upperBound...])] = "\(base)/\(id)/thumbnail"
        }
        return map
    }
}
