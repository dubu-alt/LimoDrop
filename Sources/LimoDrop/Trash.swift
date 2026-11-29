import CryptoKit
import Foundation

/// The phone-side trash: deleted items are moved (instantly, same storage) into
/// `LimoDrop 휴지통/<epoch>_<id>/<name>`, next to a `.origin` file holding where they came from.
/// A `.nomedia` file keeps them out of the gallery. Entries older than 30 days are emptied for good.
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
        // shortcut: 100 items per shell call keeps the command short; raise it if large batches feel slow.
        for (n, chunk) in stride(from: 0, to: paths.count, by: 100).map({ Array(paths[$0..<min($0 + 100, paths.count)]) }).enumerated() {
            var cmd = "T=\(shq(trashDir)); mkdir -p \"$T\" && touch \"$T/.nomedia\""
            for (i, p) in chunk.enumerated() {
                let entry = "$T/\(now)_\(n)x\(i)\(Int.random(in: 1000...9999))"
                cmd += " && mkdir \"\(entry)\" && printf '%s' \(shq(p)) > \"\(entry)/.origin\" && mv \(shq(p)) \"\(entry)/\""
                cmd += " && content call --uri content://media --method scan_file --arg \(shq(p)) >/dev/null 2>&1"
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
                + " && mv \(entry)/\(shq(t.name)) \(shq(t.origin)) && rm -rf \(entry)"
                + " && content call --uri content://media --method scan_file --arg \(shq(t.origin)) >/dev/null 2>&1; fi"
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

/// Finds which phone photos and videos already sit, byte for byte, in a Mac folder or drive.
enum BackupCheck {
    struct Result { var backedUp: [RemoteFile] = [], differs: [RemoteFile] = [], missing: [RemoteFile] = [] }

    /// Every file under `dir` (subfolders too) by name. Names are NFC, since Finder often stores Korean as NFD.
    static func index(_ dir: URL) -> [String: [(url: URL, size: Int64)]] {
        var map: [String: [(url: URL, size: Int64)]] = [:]
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
        let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants])
        while let u = walker?.nextObject() as? URL {
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true, let size = v.fileSize else { continue }
            map[u.lastPathComponent.precomposedStringWithCanonicalMapping, default: []].append((u, Int64(size)))
        }
        return map
    }

    /// Mac files with the same name and size as each phone file.
    static func candidates(_ files: [RemoteFile], _ index: [String: [(url: URL, size: Int64)]]) -> [(RemoteFile, [URL])] {
        files.compactMap { f in
            let same = (index[f.name.precomposedStringWithCanonicalMapping] ?? []).filter { $0.size == f.size }.map(\.url)
            return same.isEmpty ? nil : (f, same)
        }
    }

    static func md5(of url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var md5 = Insecure.MD5()
        while let chunk = try? h.read(upToCount: 4 << 20), !chunk.isEmpty { md5.update(data: chunk) }
        return md5.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
