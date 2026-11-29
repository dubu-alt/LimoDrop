import Foundation

let deviceRoot = "/storage/emulated/0"

struct Device: Hashable, Identifiable {
    let serial: String, state: String, model: String
    var id: String { serial }
    var ready: Bool { state == "device" }
}

enum Kind { case folder, image, video, audio, other }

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
    // Prefer a system adb; fall back to the one bundled in this app or in AndroidFileSync.
    static let path: String? = {
        let candidates = [
            "/opt/homebrew/bin/adb", "/usr/local/bin/adb",
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
            Bundle.main.resourceURL?.appendingPathComponent("adb").path ?? "",
            "/Applications/AndroidFileSync.app/Contents/Resources/adb",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    // A USB phone belongs to one adb server only. AndroidFileSync runs its own server on a private
    // port, so when it holds the phone we talk to that server instead of the default 5037.
    private static let lock = NSLock()
    private static var _port: String?
    static var port: String? {
        get { lock.withLock { _port } }
        set { lock.withLock { _port = newValue } }
    }

    @discardableResult
    static func run(_ args: [String], mergeStderr: Bool = true) -> (out: Data, code: Int32) {
        guard let path else { return (Data("adb not found".utf8), -1) }
        return spawn(path, (port.map { ["-P", $0] } ?? []) + args, mergeStderr: mergeStderr)
    }

    /// Like Process, but passes arguments as raw UTF-8. Process decomposes them (NFD), which turns
    /// Korean paths like "야구" into separate jamo the phone doesn't match.
    static func spawn(_ exe: String, _ args: [String], mergeStderr: Bool) -> (out: Data, code: Int32) {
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
        let data = reader.readDataToEndOfFile() // read before wait: avoids pipe-full deadlock
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        return (data, status & 0x7f == 0 ? (status >> 8) & 0xff : -1)
    }

    static func text(_ args: [String]) -> (String, Int32) {
        let r = run(args)
        return (String(decoding: r.out, as: UTF8.self), r.code)
    }

    static func shell(_ serial: String, _ cmd: String) -> (String, Int32) { text(["-s", serial, "shell", cmd]) }

    // File operations: each returns an error message, or nil on success.

    static func pull(_ serial: String, _ remote: String, toDir local: String) -> String? {
        let r = text(["-s", serial, "pull", remote, local])
        return r.1 == 0 ? nil : r.0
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
            let remote = dir + "/" + rel.precomposedStringWithCanonicalMapping
            let r = text(["-s", serial, "push", file.path, remote])
            if r.1 != 0 { return r.0 }
        }
        // Make new media show up in MediaStore (gallery apps, video thumbnails).
        let top = dir + "/" + local.lastPathComponent.precomposedStringWithCanonicalMapping
        _ = shell(serial, "content call --uri content://media --method scan_file --arg \(shq(top)) >/dev/null 2>&1")
        return nil
    }

    static func remove(_ serial: String, _ paths: [String]) -> String? {
        let r = shell(serial, "rm -rf " + paths.map(shq).joined(separator: " "))
        return r.1 == 0 ? nil : r.0
    }

    static func mkdir(_ serial: String, _ path: String) -> String? {
        let r = shell(serial, "mkdir -p \(shq(path))")
        return r.1 == 0 ? nil : r.0
    }

    static func devices() -> [Device] {
        let current = parseDevices(text(["devices", "-l"]).0)
        if current.contains(where: \.ready) { return current }
        // Look for another running adb server (e.g. AndroidFileSync's) that has the phone.
        for p in serverPorts() where p != (port ?? "5037") {
            let old = port
            port = p
            let found = parseDevices(text(["devices", "-l"]).0)
            if found.contains(where: \.ready) { return found }
            port = old
        }
        return current
    }

    static func serverPorts() -> [String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "command"]
        let pipe = Pipe()
        p.standardOutput = pipe
        guard (try? p.run()) != nil else { return [] }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return parseServerPorts(out)
    }

    static func parseServerPorts(_ ps: String) -> [String] {
        ps.split(separator: "\n").compactMap { line in
            guard line.contains("adb"), line.contains("server"), let r = line.range(of: "-L tcp:") else { return nil }
            let port = line[r.upperBound...].prefix(while: \.isNumber)
            return port.isEmpty ? nil : String(port)
        }
    }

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
