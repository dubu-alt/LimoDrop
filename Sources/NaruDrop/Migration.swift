import Foundation

/// The app was called LimoDrop up to 1.8.x. This carries what that version left behind over to NaruDrop.
/// The bundle identifier stays `app.limodrop`, so settings, permissions, the login item and the updater's check
/// keep working.
enum Migration {
    static let oldName = "LimoDrop"

    /// Run at launch, before anything reads these folders.
    static func localFolders() {
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        for parent in ["Application Support", "Caches"] {
            let dir = library.appendingPathComponent(parent)
            // Fails, changing nothing, when there's no old folder or the new one already exists.
            try? FileManager.default.moveItem(at: dir.appendingPathComponent(oldName), to: dir.appendingPathComponent("NaruDrop"))
        }
    }

    /// An update installed by LimoDrop lands at LimoDrop.app: rename it to NaruDrop.app and reopen it.
    /// Returns true when this process should quit now.
    static func renameBundle() -> Bool {
        let fm = FileManager.default
        let app = Bundle.main.bundleURL, folder = app.deletingLastPathComponent()
        let target = folder.appendingPathComponent("NaruDrop.app")
        guard app.lastPathComponent == oldName + ".app", !app.path.hasPrefix("/Volumes/"),
              !fm.fileExists(atPath: target.path), fm.isWritableFile(atPath: folder.path) else { return false }
        // Waits for this process to quit, renames and opens the result (the old one if the rename failed).
        let script = """
        while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
        app="$2"; mv "$2" "$3" && app="$3"; shift 3
        open "$app" --args "$@"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, "sh", String(ProcessInfo.processInfo.processIdentifier), app.path, target.path]
            + CommandLine.arguments.dropFirst()
        return (try? p.run()) != nil
    }

    /// Shell command that moves the entries of the phone's old trash folder into the new one. Prints MOVED if it did.
    static func trashCommand(from old: String, to new: String) -> String {
        "O=\(shq(old)); N=\(shq(new)); [ -d \"$O\" ] || exit 0; mkdir -p \"$N\" && touch \"$N/.nomedia\" || exit 1; "
            + "for d in \"$O\"/*/; do [ -d \"$d\" ] && mv \"$d\" \"$N/\"; done; rm -f \"$O/.nomedia\"; rmdir \"$O\"; echo MOVED"
    }
}

extension ADB {
    /// Returns true when an old trash was found and moved.
    static func migrateTrash(_ serial: String) -> Bool {
        let old = deviceRoot + "/" + Migration.oldName + " 휴지통"
        return shell(serial, Migration.trashCommand(from: old, to: trashDir)).0.contains("MOVED")
    }
}
