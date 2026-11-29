import Foundation

/// Finds a newer release on GitHub and, once the user agrees, swaps this app for the new one and relaunches it.
enum Updater {
    static let latestURL = URL(string: "https://api.github.com/repos/dubu-alt/LimoDrop/releases/latest")!
    struct Release: Equatable { let version: String, page: URL, dmg: URL }

    static var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    /// "1.10.0" is newer than "1.9.2".
    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let (p, q) = (i < x.count ? x[i] : 0, i < y.count ? y[i] : 0)
            if p != q { return p > q }
        }
        return false
    }

    /// The release from GitHub's JSON; its DMG must come from github.com.
    static func parse(_ data: Data) -> Release? {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = j["tag_name"] as? String,
              let page = (j["html_url"] as? String).flatMap(URL.init(string:)),
              let assets = j["assets"] as? [[String: Any]],
              let dmg = assets.compactMap({ $0["browser_download_url"] as? String }).first(where: { $0.hasSuffix(".dmg") }).flatMap(URL.init(string:)),
              dmg.scheme == "https", dmg.host == "github.com" else { return nil }
        return Release(version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag, page: page, dmg: dmg)
    }

    static func latest() async -> Release? {
        guard let (data, r) = try? await URLSession.shared.data(from: latestURL), (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return parse(data)
    }

    /// Downloads the DMG, checks the app inside, and leaves a helper that swaps it in and reopens it once this app
    /// quits. Returns an error message, or nil when the caller should quit now.
    static func install(_ rel: Release) async -> String? {
        let fm = FileManager.default
        let app = Bundle.main.bundleURL, folder = app.deletingLastPathComponent()
        guard !app.path.hasPrefix("/Volumes/"), fm.isWritableFile(atPath: folder.path) else {
            return String(localized: "LimoDrop can't replace itself where it is. Move it to the Applications folder, or download the update from the release page.")
        }
        guard let (file, r) = try? await URLSession.shared.download(from: rel.dmg), (r as? HTTPURLResponse)?.statusCode == 200 else {
            return String(localized: "Couldn't download the update.")
        }
        let work = fm.temporaryDirectory.appendingPathComponent("LimoDrop-update-" + UUID().uuidString)
        let dmg = work.appendingPathComponent("update.dmg"), mount = work.appendingPathComponent("mnt")
        defer { try? fm.removeItem(at: work) }
        try? fm.createDirectory(at: mount, withIntermediateDirectories: true)
        guard (try? fm.moveItem(at: file, to: dmg)) != nil,
              ADB.spawn("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path, dmg.path], mergeStderr: true).1 == 0
        else { return String(localized: "Couldn't open the update.") }
        defer { _ = ADB.spawn("/usr/bin/hdiutil", ["detach", "-force", mount.path], mergeStderr: true) }

        // Only the same app, at the version GitHub announced, with an intact signature.
        let new = mount.appendingPathComponent("LimoDrop.app")
        guard let b = Bundle(url: new), b.bundleIdentifier == Bundle.main.bundleIdentifier,
              b.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == rel.version,
              ADB.spawn("/usr/bin/codesign", ["--verify", "--deep", new.path], mergeStderr: true).1 == 0
        else { return String(localized: "The downloaded update didn't check out, so nothing was changed.") }

        let staged = folder.appendingPathComponent(".LimoDrop-update.app") // same volume, so the swap is a rename
        try? fm.removeItem(at: staged)
        guard ADB.spawn("/usr/bin/ditto", [new.path, staged.path], mergeStderr: true).1 == 0 else {
            return String(localized: "Couldn't copy the update.")
        }
        // Waits for LimoDrop to quit, swaps the apps (putting the old one back if that fails) and opens the result.
        let script = """
        while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
        if mv "$2" "$2.old" && mv "$3" "$2"; then rm -rf "$2.old"; else [ -e "$2" ] || mv "$2.old" "$2"; rm -rf "$3"; fi
        open "$2"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, "sh", String(ProcessInfo.processInfo.processIdentifier), app.path, staged.path]
        do { try p.run() } catch { return error.localizedDescription }
        return nil
    }
}
