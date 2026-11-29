import CryptoKit
import Foundation

/// The phone-side trash: deleted items are moved (instantly, same storage) into
/// `LimoDrop 휴지통/<epoch>_<id>/<name>`, next to a `.origin` file holding where they came from.
/// A `.nomedia` file keeps them out of the gallery: Android's storage layer updates the gallery itself when a file
/// moves in or out, so no rescan is needed. Entries older than 30 days are emptied for good.
struct TrashItem: Identifiable, Hashable {
    let id: String, origin: String, size: Int64, isDir: Bool, trashedAt: Date
    var name: String { (origin as NSString).lastPathComponent }
    var folder: String { (origin as NSString).deletingLastPathComponent }
    var path: String { ADB.trashDir + "/" + id + "/" + name }
    var file: RemoteFile { RemoteFile(path: path, name: name, size: size, mtime: trashedAt, isDir: isDir) }
    var daysLeft: Int { max(0, ADB.trashDays - Calendar.current.dateComponents([.day], from: trashedAt, to: .now).day!) }
}

extension ADB {
    static let trashDir = deviceRoot + "/LimoDrop 휴지통"
    static let trashDays = 30

    /// Moves items into the trash and drops them from the gallery. Returns an error message or nil.
    static func trash(_ serial: String, _ paths: [String]) -> String? {
        let now = Int(Date().timeIntervalSince1970)
        // 100 items per shell call keeps the command line short.
        for (n, chunk) in stride(from: 0, to: paths.count, by: 100).map({ Array(paths[$0..<min($0 + 100, paths.count)]) }).enumerated() {
            var cmd = "T=\(shq(trashDir)); mkdir -p \"$T\" && touch \"$T/.nomedia\""
            for (i, p) in chunk.enumerated() {
                let entry = "$T/\(now)_\(n)x\(i)\(Int.random(in: 1000...9999))"
                cmd += " && mkdir \"\(entry)\" && printf '%s' \(shq(p)) > \"\(entry)/.origin\" && mv \(shq(p)) \"\(entry)/\""
            }
            let r = shell(serial, cmd + " && echo OK")
            if !r.0.hasSuffix("OK\n") { return r.0.isEmpty ? String(localized: "Couldn't move to the trash.") : r.0 }
        }
        return nil
    }

    static func trashItems(_ serial: String) -> [TrashItem] {
        let cmd = "cd \(shq(trashDir)) 2>/dev/null || exit 0; for d in */; do d=${d%/}; o=$(cat \"$d/.origin\" 2>/dev/null) || continue; "
            + "s=$(stat -c '%s|%F' \"$d/${o##*/}\" 2>/dev/null) || continue; echo \"$d|$s|$o\"; done"
        return parseTrash(shell(serial, cmd).0)
    }

    static func parseTrash(_ out: String) -> [TrashItem] {
        out.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false)
            guard f.count == 4, let size = Int64(f[1]), let epoch = Double(f[0].prefix { $0.isNumber }) else { return nil }
            return TrashItem(id: String(f[0]), origin: String(f[3]), size: size, isDir: f[2] == "directory",
                             trashedAt: Date(timeIntervalSince1970: epoch))
        }
        .sorted { $0.trashedAt > $1.trashedAt }
    }

    /// Puts items back where they came from; an item whose old place is taken stays in the trash.
    static func restore(_ serial: String, _ items: [TrashItem]) -> String? {
        var cmd = "T=\(shq(trashDir)); taken=''"
        for t in items {
            let entry = "\"$T\"/\(shq(t.id))"
            cmd += "; if [ -e \(shq(t.origin)) ]; then taken=\"$taken\\n\(t.name)\"; else mkdir -p \(shq(t.folder))"
                + " && mv \(entry)/\(shq(t.name)) \(shq(t.origin)) && rm -rf \(entry); fi"
        }
        let out = shell(serial, cmd + "; printf '%b' \"$taken\"").0.trimmingCharacters(in: .whitespacesAndNewlines)
        return out.isEmpty ? nil : String(localized: "Something with the same name is already there, so these stayed in the trash:") + "\n" + out
    }

    static func emptyTrash(_ serial: String, _ items: [TrashItem]) -> String? {
        remove(serial, items.map { trashDir + "/" + $0.id })
    }

    /// Empties entries trashed more than `trashDays` ago.
    static func expireTrash(_ serial: String) {
        let cutoff = Int(Date().timeIntervalSince1970) - trashDays * 86_400
        _ = shell(serial, "cd \(shq(trashDir)) 2>/dev/null || exit 0; for d in */; do t=${d%%_*}; [ \"$t\" -lt \(cutoff) ] 2>/dev/null && rm -rf \"$d\"; done")
    }

    /// Every file in the phone's storage, skipping hidden folders, Android/ (app data) and the trash.
    static func allFiles(_ serial: String) -> [RemoteFile] {
        let cmd = "cd \(shq(deviceRoot)) && find . \\( -path '*/.*' -o -path ./Android -o -path \(shq("./" + (trashDir as NSString).lastPathComponent)) \\) -prune"
            + " -o -type f -exec stat -c '%s|%Y|%F|%n' {} +"
        return parseStat(shell(serial, cmd).0, dir: deviceRoot).map {
            RemoteFile(path: $0.path, name: ($0.name as NSString).lastPathComponent, size: $0.size, mtime: $0.mtime, isDir: false)
        }
    }

    /// MD5 of files in one phone folder, computed on the phone so only the hashes cross the cable.
    static func md5(_ serial: String, dir: String, names: [String]) -> [String: String] {
        guard !names.isEmpty else { return [:] }
        return parseMD5(shell(serial, "cd \(shq(dir)) && md5sum -- " + names.map(shq).joined(separator: " ")).0)
    }

    static func parseMD5(_ out: String) -> [String: String] {
        var map: [String: String] = [:]
        for line in out.split(separator: "\n") where line.count > 34 {
            let hash = line.prefix(32), sep = line.dropFirst(32).prefix(2)
            guard hash.allSatisfy(\.isHexDigit), sep == "  " else { continue }
            map[String(line.dropFirst(34))] = String(hash)
        }
        return map
    }
}

/// Finds which phone photos and videos already sit, byte for byte, in a Mac folder or drive, under any name.
enum BackupCheck {
    struct Result { var backedUp: [RemoteFile] = [], differs: [RemoteFile] = [], missing: [RemoteFile] = [] }
    struct Entry { let url: URL, size: Int64, mtime: Double }
    /// Set by the sheet when it closes, so a long check stops reading the drive.
    final class Stop: @unchecked Sendable { var on = false }

    static let cacheFile = ThumbnailStore.cacheDir.deletingLastPathComponent().appendingPathComponent("md5.json")

    /// Sorts phone files into backed up (the same bytes are somewhere under `dir`, matched by size and then MD5,
    /// whatever the name or folder), differs (a same-named file is there, but edited or converted) and missing.
    static func compare(_ media: [RemoteFile], in dir: URL, cacheFile: URL = cacheFile, stop: Stop = Stop(),
                        phoneMD5: ([String]) -> [String: String], progress: (Int, Int) -> Void = { _, _ in }) -> Result {
        var bySize: [Int64: [Entry]] = [:], names = Set<String>()
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey, .contentModificationDateKey]
        let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants])
        while !stop.on, let u = walker?.nextObject() as? URL {
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true, let size = v.fileSize, size > 0 else { continue }
            bySize[Int64(size), default: []].append(Entry(url: u, size: Int64(size), mtime: v.contentModificationDate?.timeIntervalSince1970 ?? 0))
            names.insert(u.lastPathComponent.precomposedStringWithCanonicalMapping) // Finder often stores Korean as NFD
        }
        // shortcut: the cache only grows (one line per hashed Mac file); prune it if it ever gets large.
        var cache = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: cacheFile))) ?? [:]
        defer {
            try? FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(cache).write(to: cacheFile, options: .atomic)
        }
        var r = Result()
        func leave(_ f: RemoteFile) {
            if names.contains(f.name.precomposedStringWithCanonicalMapping) { r.differs.append(f) } else { r.missing.append(f) }
        }
        let pairs = media.compactMap { f in bySize[f.size].map { (f, $0) } }
        let paired = Set(pairs.map(\.0.id))
        media.filter { !paired.contains($0.id) }.forEach(leave)
        var done = 0
        for start in stride(from: 0, to: pairs.count, by: 20) where !stop.on {
            let chunk = pairs[start..<min(start + 20, pairs.count)]
            let sums = phoneMD5(chunk.map(\.0.path))
            for (f, entries) in chunk {
                if let h = sums[f.path], entries.contains(where: { md5(of: $0, cache: &cache) == h }) { r.backedUp.append(f) } else { leave(f) }
                done += 1
                progress(done, pairs.count)
            }
        }
        return r
    }

    /// MD5 of a Mac file, remembered by path, size and modification time so a second check skips the reading.
    static func md5(of e: Entry, cache: inout [String: String]) -> String? {
        let key = "\(e.url.path)|\(e.size)|\(e.mtime)"
        if let h = cache[key] { return h }
        let h = md5(of: e.url)
        cache[key] = h
        return h
    }

    static func md5(of url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var md5 = Insecure.MD5()
        while let chunk = try? h.read(upToCount: 4 << 20), !chunk.isEmpty { md5.update(data: chunk) }
        return md5.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
