import AppKit
import CoreImage.CIFilterBuiltins
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--selftest") { SelfTest.run(); return }
        if Migration.renameBundle() { return }
        Migration.localFolders()
        NaruDropApp.main()
    }
}

struct NaruDropApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    /// Its `iconShown` is off while the Live Activity shows in the icon's place.
    @ObservedObject private var live = LiveStatus.shared
    var body: some Scene {
        Window("NaruDrop", id: "main") { ContentView().environmentObject(delegate.model).frame(minWidth: 800, minHeight: 500) }
        .commands {
            ToolbarCommands() // View → Customize Toolbar…, where "Icon and Text" lives
            CommandGroup(after: .appInfo) { Button("Check for Updates…") { Task { await delegate.checkForUpdates(manual: true) } } }
            CommandGroup(after: .pasteboard) {
                Button("Move Item Here") { delegate.model.paste(move: true) }.keyboardShortcut("v", modifiers: [.command, .option])
            }
            CommandGroup(after: .sidebar) {
                Button("Refresh") { delegate.model.load(); delegate.model.loadMac() }.keyboardShortcut("r")
            }
            CommandGroup(replacing: .help) { Button("Getting Started") { delegate.model.showGuide = true; delegate.showMain() } }
        }
        MenuBarExtra(isInserted: Binding(get: { live.iconShown }, set: { live.setIconShown($0) })) { MenuContent(delegate: delegate).environmentObject(delegate.model) } label: { MenuIcon(delegate: delegate) }
    }
}

func bg<T>(_ work: @escaping () -> T) async -> T {
    await withCheckedContinuation { c in DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: work()) } }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var devices: [Device] = []
    @Published var serial: String? {
        didSet {
            guard serial != oldValue else { return }
            history = []; path = deviceRoot; showTrash = false; load()
            if let serial {
                Task {
                    if await bg({ ADB.migrateTrash(serial) }) { load() } // the folder list changed
                    await bg { ADB.expireTrash(serial) } // the 30-day rule
                }
            }
        }
    }
    /// The phone side shows the NaruDrop trash instead of a folder.
    @Published var showTrash = false
    @Published var trash: [TrashItem] = []
    @Published var path = deviceRoot
    @Published var files: [RemoteFile] = [] { didSet { arrange() } }
    /// `files` sorted and grouped for display; `shown` is the same files flattened in display order.
    @Published private(set) var sections: [FileSection] = []
    @Published private(set) var shown: [RemoteFile] = []
    @Published var sort = SortKey(rawValue: UserDefaults.standard.string(forKey: "sort") ?? "") ?? .name {
        didSet { UserDefaults.standard.set(sort.rawValue, forKey: "sort"); arrange() }
    }
    @Published var ascending = UserDefaults.standard.object(forKey: "ascending") as? Bool ?? true {
        didSet { UserDefaults.standard.set(ascending, forKey: "ascending"); arrange() }
    }
    @Published var group = GroupKey(rawValue: UserDefaults.standard.string(forKey: "group") ?? "") ?? .none {
        didSet { UserDefaults.standard.set(group.rawValue, forKey: "group"); arrange() }
    }
    @Published var selection = Set<String>()
    /// The search field: shows only names in this phone folder that contain it.
    @Published var query = "" { didSet { arrange(); selection.formIntersection(shown.map(\.id)) } } // never act on hidden items
    /// The item whose name is being edited, and the name typed so far.
    @Published var renaming: RemoteFile?
    /// Phone items picked with Copy (⌘C), waiting for Paste (⌘V) or Move Here (⌥⌘V).
    @Published var clipboard: [RemoteFile] = []
    /// Internal storage and any SD card, with free space, for the sidebar.
    @Published var storage: [PhoneVolume] = []
    /// A one-off message that isn't an error, such as what Import New Photos did.
    @Published var notice: String?
    @Published var newName = ""
    @Published var loading = false
    @Published var busy: String?
    @Published var error: String?
    @Published var grid = true
    @Published var previewURL: URL?
    @Published var previewItems: [URL] = []
    /// The side the user last picked files on, so Space previews the right files.
    enum Pane { case phone, mac }
    @Published var activePane = Pane.phone
    /// Wireless phones seen before, kept across launches for Reconnect.
    @Published var known: [KnownPhone] = (try? JSONDecoder().decode([KnownPhone].self, from: UserDefaults.standard.data(forKey: "knownPhones") ?? Data())) ?? [] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(known), forKey: "knownPhones") }
    }
    /// Phones the user disconnected with ⓧ: not reconnected at launch until they press Reconnect.
    @Published var heldBack = Set(UserDefaults.standard.stringArray(forKey: "heldBackPhones") ?? []) {
        didSet { UserDefaults.standard.set(Array(heldBack), forKey: "heldBackPhones") }
    }
    var knownOffline: [KnownPhone] { known.filter { k in !devices.contains { $0.ready && $0.model == k.model } } }
    @Published var showWireless = false
    @Published var showGuide = false
    /// Mac files handed over by Finder's Share menu (or dropped on the Dock icon), waiting for a phone folder.
    @Published var sharing: [URL]?
    // Menu bar: see MenuBar.swift.
    @Published var plugAction = PlugAction(rawValue: UserDefaults.standard.string(forKey: "plugAction") ?? "") ?? .ask {
        didSet { UserDefaults.standard.set(plugAction.rawValue, forKey: "plugAction") }
    }
    @Published var openAtLogin = LoginItem.isOn { didSet { LoginItem.set(openAtLogin) } }
    @Published var autoUpdate = UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoUpdate, forKey: "autoUpdate") }
    }
    /// Real-time alerts: a Live Activity in the menu bar on macOS 27.3+, notifications before that. See LiveStatus.swift.
    @Published var liveAlerts = UserDefaults.standard.object(forKey: "liveAlerts") as? Bool ?? true {
        didSet { UserDefaults.standard.set(liveAlerts, forKey: "liveAlerts"); if !liveAlerts { LiveStatus.shared.turnedOff() } }
    }
    var windowShown = false
    /// Started at login: the window closes as it first appears (the app was launched hidden, so it never flashes).
    var startHidden = false
    /// Called for a phone just plugged in by USB, or just allowed on it.
    var onPlug: ((Device) -> Void)?
    private var usbNudged = false, usbUntil = Date.distantPast
    @Published var showBackupCheck = false
    /// The Mac folder last checked against; plugging in its drive checks again.
    @Published var backupFolder = UserDefaults.standard.string(forKey: "backupFolder") {
        didSet { UserDefaults.standard.set(backupFolder, forKey: "backupFolder") }
    }
    @Published var autoBackupCheck = UserDefaults.standard.object(forKey: "autoBackupCheck") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoBackupCheck, forKey: "autoBackupCheck") }
    }
    /// Backed-up photos newer than this many days stay on the phone (0 = off).
    @Published var keepRecentDays = UserDefaults.standard.integer(forKey: "keepRecentDays") {
        didSet { UserDefaults.standard.set(keepRecentDays, forKey: "keepRecentDays") }
    }
    // Mac panel: nil hides it.
    @Published var macDir: URL?
    @Published var macFiles: [URL] = []
    @Published var macSelection = Set<URL>()
    @Published var volumes: [URL] = []
    /// A copy that would replace same-named items; waits for Replace / Skip / Cancel.
    @Published var conflict: Conflict?
    struct Conflict { let names: [String]; let resolve: (_ replace: Bool) -> Void }
    let thumbs = ThumbnailStore()
    private var phoneSerials: [String: String] = [:] // wireless serial -> the phone's own serial
    private var parkedForUSB: [String: String] = [:]  // phone serial -> Wi-Fi address to resume when unplugged
    private var history: [String] = []

    var selectedFiles: [RemoteFile] { files.filter { selection.contains($0.id) } }

    init() {
        // Full-size copies from last time (previews, drags, drops) aren't needed any more.
        for d in ["NaruDrop-preview", "NaruDrop-drag", "NaruDrop-drop"] {
            try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(d))
        }
    }

    var deviceName: String { devices.first { $0.serial == serial }?.model ?? String(localized: "Phone") }

    /// No adb on this Mac: fetch Google's own copy once, so the first launch just works.
    func ensureADB() async {
        guard ADB.path == nil, busy == nil else { return }
        busy = String(localized: "Installing adb…")
        let err = await ADB.install()
        busy = nil
        if let err { error = err }
    }

    func pollDevices() async {
        // Switch to Wi-Fi phones don't come back by themselves after the Mac or adb restarts: try them once.
        let addresses = known.filter { !heldBack.contains($0.model) }.map(\.address).filter { !$0.isEmpty }
        Task { for a in addresses { _ = await bg { ADB.connect(a) } } }
        while !Task.isCancelled {
            var d = await bg { ADB.devices() }
            // A phone plugged in by USB is used over USB only and its wireless twin is dropped. Wireless debugging is
            // turned off over the cable (Samsung does this itself on USB), or adb's mDNS would reconnect it in seconds.
            // A Switch to Wi-Fi phone is only disconnected, and resumes over Wi-Fi when the cable comes out.
            let usb = Set(d.filter { $0.ready && !$0.wireless }.map(\.serial))
            for w in d where w.ready && w.wireless && !usb.isEmpty {
                if phoneSerials[w.serial] == nil { phoneSerials[w.serial] = await bg { ADB.phoneSerial(w.serial) } }
                guard let own = phoneSerials[w.serial], usb.contains(own) else { continue }
                if w.tcpMode { parkedForUSB[own] = w.serial } else { _ = await bg { ADB.shell(own, "settings put global adb_wifi_enabled 0") } }
                await bg { ADB.run(["disconnect", w.serial]) }
                d.removeAll { $0.serial == w.serial }
            }
            for (own, address) in parkedForUSB where !usb.contains(own) {
                parkedForUSB[own] = nil
                _ = await bg { ADB.connect(address) }
            }
            if polledOnce { // not the ones there at launch
                Device.plugged(old: devices, new: d).forEach { onPlug?($0) }
                // ⓧ (heldBack) is the user's own doing, not news.
                Device.unplugged(old: devices, new: d).filter { !heldBack.contains($0.model) }.forEach { LiveStatus.shared.disconnected($0.model) }
            }
            polledOnce = true
            if d != devices { devices = d }
            for w in d where w.ready && w.wireless {
                let k = KnownPhone(model: w.model, address: w.tcpMode ? w.serial : "")
                if !known.contains(k) { known.removeAll { $0.model == k.model }; known.append(k) }
            }
            if serial.map({ s in !d.contains { $0.serial == s && $0.ready } }) ?? true {
                serial = d.first(where: \.ready)?.serial
            }
            // Every 3 s with the window open or just after a USB plug-in; every 30 s from the menu bar.
            let wait = windowShown || Date() < usbUntil ? 3 : 30
            for _ in 0..<wait where !Task.isCancelled && !usbNudged { try? await Task.sleep(for: .seconds(1)) }
            usbNudged = false
            await LiveStatus.shared.lookForNewMedia(devices.filter(\.ready))
        }
    }
    private var polledOnce = false

    /// Something was plugged in by USB: look for a phone right away, and keep looking quickly while adb catches up.
    func usbPlugged() {
        usbNudged = true
        usbUntil = Date() + 20
    }

    private func arrange() {
        let q = query.trimmingCharacters(in: .whitespaces)
        sections = FileSection.arrange(q.isEmpty ? files : files.filter { $0.name.localizedStandardContains(q) },
                                       sort: sort, ascending: ascending, group: group)
        shown = sections.flatMap(\.files)
    }

    func open(_ p: String) { showTrash = false; query = ""; history.append(path); path = p; load() }
    func back() { if let p = history.popLast() { showTrash = false; query = ""; path = p; load() } }
    func up() { if path != "/" { open((path as NSString).deletingLastPathComponent) } }
    var canGoBack: Bool { !history.isEmpty }

    func load() {
        selection = []
        guard let serial else { files = []; storage = []; return } // unplugged: no stale free-space bar
        if showTrash { return loadTrash() }
        let dir = path
        thumbs.reset(serial: serial, dir: dir)
        loading = true
        Task { storage = await bg { ADB.volumes(serial) } } // free space changes with every copy and delete
        Task {
            let (f, err) = await bg { ADB.list(serial, dir) }
            guard dir == path, serial == self.serial else { return } // user moved on meanwhile
            files = f
            selection.formIntersection(f.map(\.id)) // a double-click can select the folder just left
            error = err
            loading = false
        }
    }

    /// What failed, for the error alert's title; nil says just "Error".
    var errorTitle: String?

    /// Where a ⇧-click range starts: the last item clicked without ⇧.
    private var anchor: String?

    /// Where arrow keys move from: the last item clicked or reached with an arrow.
    @Published private(set) var cursor: String?
    /// Tiles per row in the grid, set by the grid as it lays out (1 in the list).
    var columns = 1

    enum Step { case up, down, left, right }

    /// The item an arrow key goes to. Up and down jump a row (`cols` items) within a group, and into the
    /// neighbouring group at the same column when there's no row left; left and right go item by item.
    nonisolated static func step(_ groups: [[String]], from id: String?, _ dir: Step, cols: Int) -> String? {
        let flat = groups.flatMap { $0 }
        guard let id, let at = flat.firstIndex(of: id) else { return flat.first }
        switch dir {
        case .left: return flat[max(0, at - 1)]
        case .right: return flat[min(flat.count - 1, at + 1)]
        case .up, .down:
            let cols = max(1, cols)
            guard let g = groups.firstIndex(where: { $0.contains(id) }), let i = groups[g].firstIndex(of: id) else { return id }
            let items = groups[g], lastRow = (items.count - 1) / cols
            if dir == .down {
                if i + cols < items.count { return items[i + cols] }
                if i / cols < lastRow { return items[items.count - 1] } // a short last row: its last item
                guard let next = groups[(g + 1)...].first(where: { !$0.isEmpty }) else { return id }
                return next[min(i % cols, next.count - 1)]
            }
            if i - cols >= 0 { return items[i - cols] }
            guard let prev = groups[..<g].last(where: { !$0.isEmpty }) else { return id }
            return prev[min((prev.count - 1) / cols * cols + i % cols, prev.count - 1)]
        }
    }

    /// Arrow-key selection as in Finder: moves it, or with ⇧ stretches it from where the arrows started.
    @discardableResult func move(_ dir: Step, extend: Bool) -> String? {
        guard activePane == .phone, !showTrash,
              let to = Self.step(sections.map { $0.files.map(\.id) }, from: cursor ?? anchor, dir, cols: columns) else { return nil }
        cursor = to
        if extend, let range = Self.range(shown.map(\.id), from: anchor, to: to) { selection = Set(range) }
        else { anchor = to; selection = [to] }
        return to
    }

    /// ⌘↓: opens the one selected folder, or previews the selected files.
    func openSelection() -> Bool {
        guard activePane == .phone, !showTrash, let f = selectedFiles.first else { return false }
        if selectedFiles.count == 1 { activate(f) } else { preview(selectedFiles.filter { !$0.isDir }) }
        return true
    }

    /// Click selects one, ⌘-click adds or removes one, ⇧-click selects everything from the last click to here, as in Finder.
    func click(_ f: RemoteFile, command: Bool = false, shift: Bool = false) {
        activePane = .phone
        cursor = f.id
        if shift, let range = Self.range(shown.map(\.id), from: anchor, to: f.id) { selection = Set(range); return }
        anchor = f.id
        if !command { selection = [f.id] } else if selection.contains(f.id) { selection.remove(f.id) } else { selection.insert(f.id) }
    }

    /// The ids from `from` to `to` in list order, either way round; nil when `from` isn't listed.
    nonisolated static func range(_ ids: [String], from: String?, to: String) -> ArraySlice<String>? {
        guard let a = ids.firstIndex(where: { $0 == from }), let b = ids.firstIndex(of: to) else { return nil }
        return ids[min(a, b)...max(a, b)]
    }

    func activate(_ f: RemoteFile) { f.isDir ? open(f.path) : preview([f]) }

    /// Drag-out to Finder: a file promise that pulls from the phone only when dropped.
    func dragProvider(_ f: RemoteFile) -> NSItemProvider {
        let p = NSItemProvider()
        p.suggestedName = f.name
        guard let serial else { return p }
        // Plain data for files: typed promises get renamed (".jpg" -> ".jpg.jpeg") or, for text,
        // ignored by Finder. Finder needs public.folder for folders (plain data makes a junk file).
        let type = f.isDir ? UTType.folder : .data
        p.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { done in
            DispatchQueue.global(qos: .userInitiated).async {
                do { done(try Self.pullForDrag(serial, f), false, nil) } catch { done(nil, false, error) }
            }
            return nil
        }
        return p
    }

    nonisolated static func pullForDrag(_ serial: String, _ f: RemoteFile) throws -> URL {
        // shortcut: drag copies stay in the temp folder until macOS clears it.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("NaruDrop-drag/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let err = ADB.pull(serial, f.path, toDir: dir.path, size: f.isDir ? nil : f.size) {
            throw NSError(domain: "NaruDrop", code: 1, userInfo: [NSLocalizedDescriptionKey: err])
        }
        return dir.appendingPathComponent(f.name)
    }

    /// Space: Quick Look the files selected on the side last used. ←/→ page through them, as in Finder.
    func previewSelection() -> Bool {
        if activePane == .mac {
            let urls = macFiles.filter { macSelection.contains($0) && !$0.hasDirectoryPath }
            guard let first = urls.first else { return false }
            previewItems = urls
            previewURL = first
            return true
        }
        let items = selectedFiles.filter { !$0.isDir }
        guard !items.isEmpty else { return false }
        preview(items)
        return true
    }

    nonisolated static let previewRoot = FileManager.default.temporaryDirectory.appendingPathComponent("NaruDrop-preview")

    /// Pulls phone files in full and opens them in Quick Look.
    func preview(_ files: [RemoteFile]) {
        guard let serial, !files.isEmpty else { return }
        // shortcut: at most 20 per preview since each is pulled in full; raise it if people preview more at once.
        let items = Array(files.prefix(20))
        // A fresh folder each time: a reused path can show Quick Look's cached old image, and old copies pile up.
        try? FileManager.default.removeItem(at: Self.previewRoot)
        let dir = Self.previewRoot.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        run("Loading preview…", failed: "Couldn't Open the Preview") {
            for f in items { if let err = ADB.pull(serial, f.path, toDir: dir.path, size: f.size) { return err } }
            return nil
        } then: {
            self.previewItems = items.map { dir.appendingPathComponent($0.name) }
            self.previewURL = self.previewItems.first
        }
    }

    func download() {
        guard !selection.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = String(localized: "Send Here")
        guard panel.runModal() == .OK, let to = panel.url else { return }
        download(to: to) { NSWorkspace.shared.activateFileViewerSelecting($0) }
    }

    /// Pulls the selected phone files into a Mac folder (or a drive), then hands over the new URLs.
    func download(to dir: URL, then done: @escaping ([URL]) -> Void) {
        guard let serial, !selection.isEmpty else { return }
        let all = selectedFiles
        let clashes = all.filter { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.name).path) }.map(\.name)
        ask(clashes) { replace in
            let items = replace ? all : all.filter { !clashes.contains($0.name) }
            guard !items.isEmpty else { return }
            if replace { // like Finder: replaced files go to the Trash
                for n in clashes { try? FileManager.default.trashItem(at: dir.appendingPathComponent(n), resultingItemURL: nil) }
            }
            self.run("Sending \(items.count) item(s) to the Mac…", failed: "Couldn't Send to the Mac") {
                let sizes = items.map { $0.isDir ? ADB.size(serial, $0.path) : $0.size }
                return Transfers.shared.batch(sizes.reduce(0, +)) {
                    for (f, n) in zip(items, sizes) { if let err = ADB.pull(serial, f.path, toDir: dir.path, size: n) { return err } }
                    return nil
                }
            } then: { done(items.map { dir.appendingPathComponent($0.name) }) }
        }
    }

    /// Runs `go` at once when nothing clashes, otherwise after the user picks Replace or Skip.
    private func ask(_ clashes: [String], _ go: @escaping (_ replace: Bool) -> Void) {
        if clashes.isEmpty { go(true) } else { conflict = Conflict(names: clashes, resolve: go) }
    }

    // Mac side: home folders and external drives, shown next to the phone.

    func openMac(_ u: URL) { macDir = u; loadMac() }
    func openOnMac(_ u: URL) { if u.hasDirectoryPath { openMac(u) } else { NSWorkspace.shared.open(u) } }

    func loadMac() {
        macSelection = []
        guard let dir = macDir else { macFiles = []; return }
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)) ?? []
        macFiles = urls.sorted { a, b in
            let (da, db) = (a.hasDirectoryPath, b.hasDirectoryPath)
            return da != db ? da : a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
        }
    }

    /// External and removable drives (an SSD, a USB stick, an SD card) mounted on the Mac.
    func loadVolumes() {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsInternalKey], options: .skipHiddenVolumes) ?? []
        volumes = urls.filter { $0.path != "/" && (try? $0.resourceValues(forKeys: [.volumeIsInternalKey]).volumeIsInternal) != true }
        if let d = macDir, d.path.hasPrefix("/Volumes/"), !volumes.contains(where: { d.path.hasPrefix($0.path) }) {
            openMac(FileManager.default.homeDirectoryForCurrentUser) // its drive went away
        }
    }

    func eject(_ v: URL) {
        run("Ejecting…", failed: "Couldn't Eject") {
            do { try NSWorkspace.shared.unmountAndEjectDevice(at: v); return nil } catch { return error.localizedDescription }
        } then: { self.loadVolumes() }
    }

    func copyToMac() {
        guard let dir = macDir else { return }
        download(to: dir) { urls in self.loadMac(); self.macSelection = Set(urls) }
    }

    /// Something dropped on the Mac panel: phone items arrive as file promises, Finder items as file URLs.
    /// Phone items don't carry their name until pulled, so everything is fetched first, then checked for clashes.
    func receiveOnMac(_ providers: [NSItemProvider]) {
        guard let dir = macDir else { return }
        busy = String(localized: "Copying \(providers.count) item(s) to the Mac…")
        Task {
            var items: [URL] = []
            for p in providers {
                do { if let u = try await Self.fetch(p) { items.append(u) } } catch let e {
                    if e.localizedDescription != Transfers.cancelMessage { self.error = e.localizedDescription }
                }
            }
            busy = nil
            items.removeAll { $0.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL } // dropped on its own folder
            let fm = FileManager.default
            let clashes = items.map(\.lastPathComponent).filter { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
            ask(clashes) { replace in
                for u in items where replace || !clashes.contains(u.lastPathComponent) {
                    let dest = dir.appendingPathComponent(u.lastPathComponent)
                    do {
                        if fm.fileExists(atPath: dest.path) { try fm.trashItem(at: dest, resultingItemURL: nil) } // Trash, not delete
                        if u.path.hasPrefix(Self.staging.path) { try fm.moveItem(at: u, to: dest) } else { try fm.copyItem(at: u, to: dest) }
                    } catch let e { self.error = e.localizedDescription }
                }
                self.loadMac()
            }
        }
    }

    // shortcut: skipped or cancelled drops stay here until macOS clears the temp folder.
    nonisolated static let staging = FileManager.default.temporaryDirectory.appendingPathComponent("NaruDrop-drop")

    /// A local file for a dropped item: a Finder item as it is, a phone item pulled into `staging`.
    nonisolated static func fetch(_ p: NSItemProvider) async throws -> URL? {
        if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            let data = try await p.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data
            return data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
        }
        let type = p.hasItemConformingToTypeIdentifier(UTType.folder.identifier) ? UTType.folder : .data
        let name = p.suggestedName
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<URL?, Error>) in
            _ = p.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, err in
                guard let url else { return c.resume(throwing: err ?? CocoaError(.fileReadUnknown)) }
                // The provider deletes its copy after this returns, so keep our own.
                let keep = staging.appendingPathComponent(UUID().uuidString)
                do {
                    try FileManager.default.createDirectory(at: keep, withIntermediateDirectories: true)
                    let dest = keep.appendingPathComponent(name ?? url.lastPathComponent)
                    try FileManager.default.moveItem(at: url, to: dest)
                    c.resume(returning: dest)
                } catch { c.resume(throwing: error) }
            }
        }
    }

    func chooseUpload() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Send to Phone")
        if panel.runModal() == .OK { upload(panel.urls) }
    }

    /// Sends Mac files to the open phone folder, or to `dest` (then opens it).
    func upload(_ all: [URL], to dest: String? = nil) {
        guard let serial, !all.isEmpty else { return }
        let dir = dest ?? path
        Task {
            let onPhone = dest == nil ? Set(files.map(\.name)) : Set(await bg { ADB.list(serial, dir).0 }.map(\.name))
            let clashes = all.map { $0.lastPathComponent.precomposedStringWithCanonicalMapping }.filter(onPhone.contains)
            ask(clashes) { replace in
                let urls = replace ? all : all.filter { !clashes.contains($0.lastPathComponent.precomposedStringWithCanonicalMapping) }
                guard !urls.isEmpty else { return }
                LiveStatus.shared.sentToPhone(urls)
                self.run("Sending \(urls.count) item(s) to the phone…", failed: "Couldn't Send to the Phone") {
                    Transfers.shared.batch(urls.reduce(0) { $0 + Transfers.localSize($1) }) {
                        for u in urls { if let err = ADB.push(serial, u, toDir: dir) { return err } }
                        return nil
                    }
                } then: { dest == nil || dir == self.path ? self.load() : self.open(dir) }
            }
        }
    }

    /// Delete never erases at once: items go to the phone's NaruDrop trash for 30 days.
    func deleteSelected() { moveToTrash(selectedFiles) }

    func moveToTrash(_ items: [RemoteFile], then done: @escaping () -> Void = {}) {
        guard let serial, !items.isEmpty else { return }
        let paths = items.map(\.path)
        run("Moving \(items.count) item(s) to the trash…", failed: "Couldn't Move to Trash") { ADB.trash(serial, paths) } then: { self.load(); done() }
    }

    func openTrash() { query = ""; showTrash = true; loadTrash() }

    func loadTrash() {
        guard let serial else { return }
        selection = []
        Task { trash = await bg { ADB.trashItems(serial) } }
    }

    func restore(_ items: [TrashItem]) {
        guard let serial, !items.isEmpty else { return }
        run("Restoring…", failed: "Couldn't Restore") { ADB.restore(serial, items) } then: { self.loadTrash() }
    }

    func emptyTrash(_ items: [TrashItem]) {
        guard let serial, !items.isEmpty else { return }
        run("Emptying the trash…", failed: "Couldn't Empty the Trash") { ADB.emptyTrash(serial, items) } then: { self.loadTrash() }
    }

    /// Compares the phone's photos and videos (all of them, or the ones here or selected) with the Mac panel's
    /// folder and its subfolders, by content.
    func checkBackup(wholePhone: Bool, stop: BackupCheck.Stop, progress: @escaping (String) -> Void) async -> BackupCheck.Result {
        guard let serial, let macDir else { return .init() }
        backupFolder = macDir.path
        let here = selection.isEmpty ? files : selectedFiles
        let report: (String) -> Void = { s in DispatchQueue.main.async { progress(s) } }
        let r = await bg {
            report(String(localized: "Listing photos and videos on the phone…"))
            let media = (wholePhone ? ADB.allFiles(serial) : here).filter { $0.kind == .image || $0.kind == .video }
            report(String(localized: "Looking through the Mac folder…"))
            return BackupCheck.compare(media, in: macDir, stop: stop, phoneMD5: { ADB.md5(serial, dir: "/", names: $0) }) { done, total in
                report(String(localized: "Comparing contents… \(done)/\(total)"))
            }
        }
        if !stop.on { LiveStatus.shared.backupChecked(r) } // not when the sheet closed or switched to the other choice
        return r
    }

    /// The backup folder's drive was plugged in: open it and check again.
    func driveMounted(_ volume: URL) {
        guard autoBackupCheck, serial != nil, !showBackupCheck, let f = backupFolder,
              f == volume.path || f.hasPrefix(volume.path + "/"), FileManager.default.fileExists(atPath: f) else { return }
        openMac(URL(fileURLWithPath: f))
        showBackupCheck = true
    }

    /// Deletes for good the trash entries that came from `origins`, e.g. files a backup check just cleaned up.
    func emptyTrash(from origins: Set<String>, then done: @escaping () -> Void) {
        guard let serial else { return }
        run("Emptying the trash…", failed: "Couldn't Empty the Trash", { ADB.emptyTrash(serial, ADB.trashItems(serial).filter { origins.contains($0.origin) }) }, then: done)
    }

    /// Return or Rename… on one item: opens the name field.
    func beginRename(_ f: RemoteFile? = nil) -> Bool {
        guard !showTrash, let f = f ?? (selection.count == 1 ? shown.first { selection.contains($0.id) } : nil) else { return false }
        newName = f.name
        renaming = f
        return true
    }

    func rename(_ f: RemoteFile, to typed: String) {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard let serial, name != f.name else { return }
        guard Self.validName(name) else { error = String(localized: "A name can't be empty or contain “/”."); return }
        run("Renaming…", failed: "Couldn't Rename") { ADB.rename(serial, f.path, to: name) } then: { self.load() }
    }

    nonisolated static func validName(_ n: String) -> Bool { !n.isEmpty && !n.contains("/") && n != "." && n != ".." }

    // Copy and move inside the phone, as in Finder: ⌘C, then ⌘V (copy) or ⌥⌘V (move) in another folder.

    func copySelection() { if activePane == .phone, !showTrash, !selection.isEmpty { clipboard = selectedFiles } }

    /// The phone paths as text on the Mac clipboard, as ⌘C leaves them; Paste (⌘V) is enabled while text is there.
    var clipboardText: String { clipboard.map(\.path).joined(separator: "\n") }

    /// Copies or moves the picked items into `folder`, or into the open folder.
    func paste(move: Bool, into folder: String? = nil) {
        guard let serial, activePane == .phone, !showTrash, !clipboard.isEmpty else { return }
        let dir = folder ?? path, items = clipboard
        if Self.intoItself(items, dir) { error = String(localized: "A folder can't go inside itself."); return }
        Task {
            let there = folder == nil ? files.map(\.name) : await bg { ADB.list(serial, dir).0.map(\.name) }
            var taken = Set(there.map { $0.lowercased() }) // phone storage ignores case
            var pairs: [(from: String, to: String)] = [], clashes: [String] = []
            for f in items {
                if (f.path as NSString).deletingLastPathComponent == dir { // same folder: a move does nothing, a copy gets a new name
                    if !move { let n = Self.copyName(f.name, taken: taken); taken.insert(n.lowercased()); pairs.append((f.path, dir + "/" + n)) }
                    continue
                }
                if let old = there.first(where: { $0.lowercased() == f.name.lowercased() }) { clashes.append(old) }
                pairs.append((f.path, dir + "/" + f.name))
            }
            guard !pairs.isEmpty else { return }
            ask(clashes) { replace in
                let go = replace ? pairs : pairs.filter { p in !clashes.contains { $0.lowercased() == (p.to as NSString).lastPathComponent.lowercased() } }
                guard !go.isEmpty else { return }
                let old = replace ? clashes.map { dir + "/" + $0 } : []
                self.run(move ? "Moving \(go.count) item(s)…" : "Copying \(go.count) item(s)…", failed: move ? "Couldn't Move" : "Couldn't Copy") {
                    if !old.isEmpty, let err = ADB.trash(serial, old) { return err } // replaced items wait in the trash, not gone
                    return ADB.copy(serial, go, move: move)
                } then: {
                    if move { self.clipboard = [] } // moved items aren't where Copy saw them any more
                    self.load()
                }
            }
        }
    }

    nonisolated static func intoItself(_ items: [RemoteFile], _ dir: String) -> Bool {
        items.contains { $0.isDir && (dir == $0.path || dir.hasPrefix($0.path + "/")) }
    }

    /// "a.jpg" -> "a copy.jpg", then "a copy 2.jpg", … until the name is free (compared ignoring case).
    nonisolated static func copyName(_ name: String, taken: Set<String>) -> String {
        let ext = (name as NSString).pathExtension, base = (name as NSString).deletingPathExtension
        for n in 1... {
            let stem = n == 1 ? String(localized: "\(base) copy") : String(localized: "\(base) copy \(n)")
            let candidate = ext.isEmpty ? stem : stem + "." + ext
            if !taken.contains(candidate.lowercased()) { return candidate }
        }
        return name
    }

    /// Copies the phone's photos and videos under DCIM that `dir` (or its subfolders) doesn't have yet, judged by
    /// name and size, into `dir`. A same-named file of another size is left alone, never overwritten.
    func importNew(to dir: URL) {
        guard let serial else { return }
        run("Looking for new photos and videos…", failed: "Couldn't Import") {
            var have = Set<String>() // "name|size" of every file under dir
            let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
            while let u = walker?.nextObject() as? URL {
                if let n = try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize { have.insert("\(u.lastPathComponent.precomposedStringWithCanonicalMapping)|\(n)") }
            }
            let fresh = ADB.media(serial, under: deviceRoot + "/DCIM").filter { !have.contains("\($0.name.precomposedStringWithCanonicalMapping)|\($0.size)") }
            let fm = FileManager.default
            let todo = fresh.filter { !fm.fileExists(atPath: dir.appendingPathComponent($0.name).path) }
            let skipped = fresh.count - todo.count
            DispatchQueue.main.async { self.busy = String(localized: "Importing \(todo.count) new item(s)…") }
            let err = Transfers.shared.batch(todo.reduce(0) { $0 + $1.size }) { () -> String? in
                for f in todo { if let err = ADB.pull(serial, f.path, toDir: dir.path, size: f.size) { return err } }
                return nil
            }
            if err == nil {
                let msg = todo.isEmpty ? String(localized: "No new photos or videos.") : String(localized: "Imported \(todo.count) new photo(s) and video(s).")
                let note = skipped > 0 ? msg + "\n" + String(localized: "\(skipped) item(s) were skipped: a different file with the same name is already in the folder.") : msg
                DispatchQueue.main.async { self.notice = note }
            }
            return err
        } then: { self.loadMac() }
    }

    func mkdir(_ name: String) {
        guard let serial, !name.isEmpty, !name.contains("/") else { return }
        let p = path + "/" + name
        run("Creating folder…", failed: "Couldn't Create the Folder") { ADB.mkdir(serial, p) } then: { self.load() }
    }

    // Wireless debugging. The sheet closes itself once a wireless phone shows up.
    func switchToWireless(_ serial: String) { run("Switching to Wi-Fi…") { ADB.switchToWireless(serial) } then: {} }
    func pair(_ addr: String, _ code: String) { run("Pairing…") { ADB.pairAndConnect(addr, code) } then: {} }
    func connect(_ addr: String) { run("Connecting…") { ADB.connect(addr) } then: {} }
    func disconnect(_ serial: String) {
        if let d = devices.first(where: { $0.serial == serial }) { heldBack.insert(d.model) }
        Task { await bg { ADB.disconnect(serial) } }
    }
    func reconnect(_ k: KnownPhone) { heldBack.remove(k.model); run("Reconnecting…") { ADB.reconnect(k) } then: {} }
    func forget(_ k: KnownPhone) { known.removeAll { $0 == k } }

    /// Runs `work` off the main thread; it returns an error message or nil.
    private func run(_ label: String.LocalizationValue, failed: String.LocalizationValue? = nil,
                     _ work: @escaping () -> String?, then done: @escaping () -> Void) {
        busy = String(localized: label)
        Task {
            let err = await bg(work)
            busy = nil
            if err == Transfers.cancelMessage { load(); loadMac() } // show what got through before Stop
            else if let err { errorTitle = failed.map { String(localized: $0) }; error = err; LiveStatus.shared.transferFailed(err) } else { done() }
        }
    }

    /// The alert's wording for an error: a plain cause and what to do, then the phone's own message when that's all we had.
    nonisolated static func explain(_ raw: String) -> String {
        let r = raw.lowercased()
        let plain: String.LocalizationValue? =
            r.contains("no space left") ? "There isn't enough space. Free some up and try again."
            : r.contains("permission denied") || r.contains("read-only file system") ? "The phone doesn't allow writing here. Pick another folder."
            : r.contains("no such file") ? "It isn't there any more. Refresh (⌘R) to see the folder as it is now."
            : r.contains("device offline") || r.contains("no devices") || r.contains("device not found") || r.contains("device '") && r.contains("not found")
                ? "The phone disconnected. Check the cable and that USB debugging is on, then try again."
            : nil
        guard let plain else { return raw }
        return String(localized: plain) + "\n\n" + raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum SortKey: String, CaseIterable { case name = "Name", date = "Date", size = "Size", kind = "Kind" }
enum GroupKey: String, CaseIterable { case none = "None", kind = "Kind", date = "Date" }

struct FileSection: Identifiable {
    let id: String, title: String, files: [RemoteFile]

    /// Folders first, then by `sort`; ties go by name. Groups by kind or by day (newest day first,
    /// unless sorting by date ascending).
    static func arrange(_ files: [RemoteFile], sort: SortKey, ascending: Bool, group: GroupKey) -> [FileSection] {
        let kinds: [Kind] = [.folder, .image, .video, .audio, .other]
        func cmp<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult { a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame }
        let sorted = files.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            var r: ComparisonResult
            switch sort {
            case .name: r = a.name.localizedStandardCompare(b.name)
            case .date: r = cmp(a.mtime, b.mtime)
            case .size: r = cmp(a.size, b.size)
            case .kind: r = cmp(kinds.firstIndex(of: a.kind)!, kinds.firstIndex(of: b.kind)!)
                if r == .orderedSame { r = a.ext.compare(b.ext) }
            }
            if r == .orderedSame { return a.name.localizedStandardCompare(b.name) == .orderedAscending }
            return ascending ? r == .orderedAscending : r == .orderedDescending
        }
        switch group {
        case .none:
            return [FileSection(id: "", title: "", files: sorted)]
        case .kind:
            let titles: [Kind: String.LocalizationValue] = [.folder: "Folders", .image: "Photos", .video: "Videos", .audio: "Audio", .other: "Other Files"]
            return kinds.compactMap { k in
                let fs = sorted.filter { $0.kind == k }
                return fs.isEmpty ? nil : FileSection(id: "\(k)", title: String(localized: titles[k]!), files: fs)
            }
        case .date:
            let days = Dictionary(grouping: sorted) { Calendar.current.startOfDay(for: $0.mtime) }
            let oldestFirst = sort == .date && ascending
            return days.keys.sorted { oldestFirst ? $0 < $1 : $0 > $1 }.map { d in
                FileSection(id: "\(d.timeIntervalSince1970)", title: d.formatted(.dateTime.year().month(.wide).day().weekday(.wide)), files: days[d]!)
            }
        }
    }
}

let macPlaces: [(String, String, URL)] = {
    let fm = FileManager.default
    return [("Home", "house", fm.homeDirectoryForCurrentUser),
            ("Desktop", "menubar.dock.rectangle", fm.urls(for: .desktopDirectory, in: .userDomainMask)[0]),
            ("Mac Documents", "doc", fm.urls(for: .documentDirectory, in: .userDomainMask)[0]),
            ("Downloads", "arrow.down.circle", fm.urls(for: .downloadsDirectory, in: .userDomainMask)[0])]
}()

let places: [(String, String, String)] = [
    ("Internal Storage", "internaldrive", ""), ("Camera", "camera", "/DCIM/Camera"), ("DCIM", "photo.on.rectangle", "/DCIM"),
    ("Pictures", "photo", "/Pictures"), ("Screenshots", "camera.viewfinder", "/Pictures/Screenshots"),
    ("Movies", "film", "/Movies"), ("Music", "music.note", "/Music"), ("Download", "arrow.down.circle", "/Download"),
    ("Documents", "doc", "/Documents"),
]

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var confirmDelete = false
    @State private var askFolder = false
    @State private var folderName = ""
    @AppStorage("sidebarPhoneOpen") private var phoneOpen = true // the sidebar's Phone and My Mac sections fold
    @AppStorage("sidebarMacOpen") private var macOpen = true

    var body: some View {
        NavigationSplitView {
            List {
                Section("Device") {
                    // How to connect is explained in the middle of the window; the sidebar only flags a missing adb.
                    if ADB.path == nil {
                        HStack {
                            Text("adb not found").foregroundStyle(.red)
                            Spacer()
                            Button("Install") { Task { await model.ensureADB() } }
                                .buttonStyle(.borderless).controlSize(.small).disabled(model.busy != nil)
                        }
                    }
                    ForEach(model.devices) { d in
                        HStack {
                            Button { if d.ready { model.serial = d.serial } } label: {
                                HStack {
                                    Label(d.model, systemImage: d.wireless ? "wifi" : "iphone")
                                    Spacer()
                                    if !d.ready {
                                        Text(d.state == "unauthorized" ? "Tap Allow on the phone" : "Connecting…")
                                            .font(.caption).foregroundStyle(.orange)
                                    } else if d.serial == model.serial, model.devices.filter(\.ready).count > 1 {
                                        Image(systemName: "checkmark").foregroundStyle(Side.phone).accessibilityLabel("Selected")
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            if d.wireless {
                                Button { model.disconnect(d.serial) } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain).foregroundStyle(.secondary)
                                    .help(d.tcpMode ? "Disconnect (you can reconnect later)" : "Disconnect and turn off Wireless debugging on the phone")
                                    .accessibilityLabel("Disconnect")
                            }
                        }
                        .fontWeight(d.serial == model.serial ? .semibold : .regular)
                        .contextMenu { if d.wireless { Button("Disconnect") { model.disconnect(d.serial) } } }
                    }
                    ForEach(model.knownOffline) { k in
                        HStack {
                            Label(k.model, systemImage: "wifi.slash").foregroundStyle(.secondary).lineLimit(1)
                            Spacer()
                            Button("Reconnect") { model.reconnect(k) }
                                .buttonStyle(.borderless).controlSize(.small).fixedSize().disabled(model.busy != nil)
                        }
                        .help(k.address.isEmpty ? "Turn on Wireless debugging on the phone (same Wi-Fi). It connects by itself in a few seconds." : "Reconnect")
                        .contextMenu { Button("Forget This Phone") { model.forget(k) } }
                    }
                    Button { model.showWireless = true } label: { Label("Connect Wirelessly…", systemImage: "wifi.circle") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).disabled(ADB.path == nil)
                }
                Section {
                    if phoneOpen {
                        ForEach(places, id: \.0) { p in
                            SidebarRow(title: LocalizedStringKey(p.0), icon: p.1, current: model.serial != nil && !model.showTrash && model.path == deviceRoot + p.2) { model.open(deviceRoot + p.2) }
                                .disabled(model.serial == nil)
                        }
                        ForEach(model.storage.filter(\.isSD), id: \.path) { v in
                            SidebarRow(title: "SD Card", icon: "sdcard", current: !model.showTrash && model.path.hasPrefix(v.path)) { model.open(v.path) }
                        }
                        SidebarRow(title: "NaruDrop Trash", icon: "trash", current: model.serial != nil && model.showTrash) { model.openTrash() }.disabled(model.serial == nil)
                        ForEach(model.storage, id: \.path) { StorageBar(volume: $0) }
                    }
                } header: {
                    FoldHeader(open: $phoneOpen) {
                        Label(model.serial == nil ? String(localized: "Phone") : model.deviceName, systemImage: "iphone").foregroundStyle(Side.phone)
                    }
                }
                Section {
                    if macOpen {
                        ForEach(macPlaces, id: \.0) { p in
                            SidebarRow(title: LocalizedStringKey(p.0), icon: p.1, current: model.macDir == p.2) { model.openMac(p.2) }
                        }
                        ForEach(model.volumes, id: \.self) { v in
                            SidebarRow(title: LocalizedStringKey((try? v.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName) ?? v.lastPathComponent),
                                       icon: "externaldrive.fill", current: model.macDir == v) { model.openMac(v) } trailing: {
                                Button { model.eject(v) } label: { Image(systemName: "eject.fill") }
                                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Eject").accessibilityLabel("Eject")
                            }
                        }
                    }
                } header: {
                    FoldHeader(open: $macOpen) { Label("My Mac", systemImage: "laptopcomputer").foregroundStyle(Side.mac) }
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200)
        } detail: {
            HSplitView {
            VStack(spacing: 0) {
            PhoneHeader()
            Divider()
            Group {
                if model.serial == nil {
                    SetupGuide()
                } else if model.showTrash {
                    TrashView()
                } else if !model.loading && model.files.isEmpty && model.error == nil {
                    ContentUnavailableView("Empty folder", systemImage: "folder", description: Text("Drop files here to upload them to the phone."))
                } else if !model.loading && model.shown.isEmpty && !model.query.isEmpty {
                    ContentUnavailableView("No Results for “\(model.query)”", systemImage: "magnifyingglass",
                                           description: Text("Only this folder is searched, not the folders inside it."))
                } else if model.grid {
                    GridBrowser()
                } else {
                    ListBrowser()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity) // keeps the header at the top when the view is short
            .overlay { if model.loading { ProgressView() } }
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                Task {
                    var urls: [URL] = []
                    for p in providers {
                        if let u = try? await p.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data,
                           let url = URL(dataRepresentation: u, relativeTo: nil) { urls.append(url) }
                    }
                    model.upload(urls)
                }
                return true
            }
            }
            .frame(minWidth: 320, maxWidth: .infinity)
            if model.macDir != nil { MacPane().frame(minWidth: 280, idealWidth: 380, maxWidth: .infinity) }
            }
            .overlay(alignment: .bottom) {
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    let t = Transfers.shared.last
                    if model.busy != nil || t != nil { // a drag to Finder copies with no busy label of its own
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack { ProgressView().controlSize(.small); Text(model.busy ?? String(localized: "Copying…")) }
                                if let t, t.total > 0 { TransferProgress(t: t) }
                            }
                            if t != nil {
                                Button { Transfers.shared.cancel() } label: { Image(systemName: "xmark.circle.fill").font(.title2) }
                                    .buttonStyle(.plain).foregroundStyle(.secondary)
                                    .help("Stop Transfer").accessibilityLabel("Stop Transfer")
                                    .keyboardShortcut(".", modifiers: .command)
                            }
                        }
                        .padding(.vertical, 8).padding(.horizontal, 12)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)).padding()
                    }
                }
            }
            .onKeyPress(.space) { model.previewSelection() ? .handled : .ignored }
            .onKeyPress(.return) { model.activePane == .phone && model.beginRename() ? .handled : .ignored } // as in Finder
            .quickLookPreview($model.previewURL, in: model.previewItems)
            .navigationTitle("NaruDrop")
            // Customizable, so right-clicking the toolbar offers "Icon and Text" for anyone the bare icons don't speak to.
            .toolbar(id: "main") {
                ToolbarItem(id: "back", placement: .navigation) {
                    Button("Back", systemImage: "chevron.left") { model.back() }.disabled(!model.canGoBack)
                        .keyboardShortcut("[")
                }
                ToolbarItem(id: "up", placement: .navigation) {
                    Button("Up", systemImage: "arrow.up") { model.up() }.keyboardShortcut(.upArrow)
                }
                ToolbarItem(id: "view") {
                    Picker("View", selection: $model.grid) {
                        Label("Grid", systemImage: "square.grid.2x2").tag(true)
                        Label("List", systemImage: "list.bullet").tag(false)
                    }.pickerStyle(.segmented).labelStyle(.iconOnly)
                }
                ToolbarItem(id: "sort") {
                    Menu {
                        Picker("Sort By", selection: $model.sort) {
                            ForEach(SortKey.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                        }.pickerStyle(.inline)
                        Picker("Order", selection: $model.ascending) {
                            Text("Ascending").tag(true)
                            Text("Descending").tag(false)
                        }.pickerStyle(.inline)
                        Picker("Group By", selection: $model.group) {
                            ForEach(GroupKey.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                        }.pickerStyle(.inline)
                    } label: { Label("Sort and Group", systemImage: "arrow.up.arrow.down") }
                    .help("Sort and Group")
                }
                ToolbarItem(id: "newFolder") {
                    Button("New Folder", systemImage: "folder.badge.plus") { askFolder = true }.help("New Folder")
                        .disabled(model.serial == nil || model.showTrash)
                        .keyboardShortcut("n", modifiers: [.command, .shift])
                }
                // Arrows that say which way, not the share icon (that's Finder's Share menu).
                // With the Mac panel open its headers carry the send buttons; two "Send to Mac" that act differently confuse.
                // Off rather than hidden, so the toolbar doesn't shift when the panel opens or closes.
                ToolbarItem(id: "sendToPhone") {
                    Button("Send to Phone…", systemImage: "iphone.and.arrow.forward") { model.chooseUpload() }.help("Send Mac files to the phone")
                        .disabled(model.serial == nil || model.showTrash || model.macDir != nil)
                }
                ToolbarItem(id: "sendToMac") {
                    Button("Send to Mac…", systemImage: "laptopcomputer.and.arrow.down") { model.download() }.help("Send the selected files to a Mac folder")
                        .disabled(model.selection.isEmpty || model.macDir != nil)
                }
                ToolbarItem(id: "delete") {
                    Button("Delete", systemImage: "trash") { confirmDelete = true }.help("Delete")
                        .disabled(model.selection.isEmpty).keyboardShortcut(.delete, modifiers: .command)
                }
                ToolbarItem(id: "macPanel") {
                    Button(model.macDir == nil ? "Show Mac Panel" : "Hide Mac Panel", systemImage: "sidebar.right") {
                        model.macDir == nil ? model.openMac(macPlaces[0].2) : (model.macDir = nil)
                    }.help(model.macDir == nil ? "Show Mac Panel" : "Hide Mac Panel")
                }
                ToolbarItem(id: "search") {
                    SearchField(text: $model.query, prompt: String(localized: "Search This Folder"))
                        .frame(minWidth: 120, idealWidth: 200, maxWidth: 260)
                }
            }
        }
        .onAppear {
            if model.startHidden {
                model.startHidden = false
                DispatchQueue.main.async { dismissWindow(id: "main"); NSApp.unhide(nil) }
                return
            }
            model.loadVolumes()
            model.windowShown = true
            NSApp.setActivationPolicy(.regular)
        }
        .onDisappear { // closed: stay in the menu bar, without a Dock icon
            model.windowShown = false
            NSApp.setActivationPolicy(.accessory)
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { n in
            model.loadVolumes()
            if let v = n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL { model.driveMounted(v) }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in model.loadVolumes() }
        .sheet(isPresented: $model.showWireless) { WirelessSheet(model: model).environmentObject(model) }
        .sheet(isPresented: Binding(get: { model.sharing != nil }, set: { if !$0 { model.sharing = nil } })) {
            SendSheet(urls: model.sharing ?? []).environmentObject(model)
        }
        .sheet(isPresented: $model.showGuide) {
            VStack(spacing: 0) {
                SetupGuide()
                Divider()
                HStack { Spacer(); Button("Done") { model.showGuide = false }.keyboardShortcut(.defaultAction) }.padding(12)
            }
            .frame(width: 560, height: 600).environmentObject(model)
        }
        .confirmationDialog("Move \(model.selection.count) item(s) to the NaruDrop trash on the phone?",
                            isPresented: $confirmDelete) {
            Button("Move to Trash", role: .destructive) { model.deleteSelected() }
        } message: { Text("You can restore them from the trash for 30 days.") }
        .sheet(isPresented: $model.showBackupCheck) { BackupCheckSheet().environmentObject(model) }
        .alert("New Folder", isPresented: $askFolder) {
            TextField("Name", text: $folderName)
            Button("Create") { model.mkdir(folderName); folderName = "" }
            Button("Cancel", role: .cancel) { folderName = "" }
        }
        .alert("Rename", isPresented: Binding(get: { model.renaming != nil }, set: { if !$0 { model.renaming = nil } }),
               presenting: model.renaming) { f in
            TextField("Name", text: $model.newName)
            Button("Rename") { model.rename(f, to: model.newName) }
            Button("Cancel", role: .cancel) {}
        }
        .alert(Text(model.errorTitle ?? String(localized: "Error")),
               isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil; model.errorTitle = nil } })) {
            Button("OK") {}
        } message: { Text(AppModel.explain(model.error ?? "")) }
        .alert("Import New Photos", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("OK") {}
        } message: { Text(model.notice ?? "") }
        .confirmationDialog("\(model.conflict?.names.count ?? 0) item(s) with the same name already exist. Replace them?",
                            isPresented: Binding(get: { model.conflict != nil }, set: { if !$0 { model.conflict = nil } }),
                            presenting: model.conflict) { c in
            Button("Replace", role: .destructive) { c.resolve(true) }
            Button("Skip") { c.resolve(false) }
            Button("Cancel", role: .cancel) {}
        } message: { c in Text(c.names.prefix(5).joined(separator: "\n") + (c.names.count > 5 ? "\n…" : "")) }
    }
}

/// The toolbar's search box. Not `.searchable`: built with the macOS 26 SDK, its search item
/// crashes AppKit as soon as View → Customize Toolbar… opens.
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    let prompt: String
    func makeNSView(context: Context) -> NSSearchField {
        let f = NSSearchField()
        f.placeholderString = prompt
        f.sendsSearchStringImmediately = true // filter as you type, and on the ✕ button
        f.target = context.coordinator
        f.action = #selector(Coordinator.changed(_:))
        return f
    }
    func updateNSView(_ f: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if f.stringValue != text { f.stringValue = text }
    }
    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }
    final class Coordinator: NSObject {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        @objc func changed(_ f: NSSearchField) { text.wrappedValue = f.stringValue }
    }
}

/// A sidebar entry: the whole row is clickable and the current place is highlighted.
enum ShareMenu {
    /// macOS lists new Share extensions switched off; this opens the page where the user switches NaruDrop on.
    static func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.share-services")!)
    }
}

/// Where Finder's Share → NaruDrop sends the files on the phone.
struct SendSheet: View {
    @EnvironmentObject var model: AppModel
    let urls: [URL]
    @AppStorage("shareDest") private var dest = "/Download"
    @State private var bytes: Int64?

    var body: some View {
        let ready = model.devices.filter(\.ready)
        VStack(alignment: .leading, spacing: 14) {
            Text("Send to Phone").font(.title3.bold())
            HStack {
                Image(systemName: "doc.on.doc")
                Text(urls.count == 1 ? urls[0].lastPathComponent : String(localized: "\(urls[0].lastPathComponent) and \(urls.count - 1) more"))
                    .lineLimit(1).truncationMode(.middle)
                if let bytes { Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)).foregroundStyle(.secondary) }
            }
            if ready.isEmpty {
                Label("Connect a phone to send these. Plug it in and NaruDrop picks it up.", systemImage: "cable.connector")
                    .foregroundStyle(.orange)
            } else {
                if ready.count > 1 {
                    Picker("Phone", selection: $model.serial) { ForEach(ready) { Text($0.model).tag(Optional($0.serial)) } }
                }
                Picker("Folder", selection: $dest) {
                    ForEach(places, id: \.2) { p in Label(LocalizedStringKey(p.0), systemImage: p.1).tag(p.2) }
                    let open = String(model.path.dropFirst(deviceRoot.count))
                    if model.path.hasPrefix(deviceRoot), !places.contains(where: { $0.2 == open }) {
                        Label(String(localized: "Open folder: \((model.path as NSString).lastPathComponent)"), systemImage: "folder").tag(open)
                    }
                }
                .pickerStyle(.radioGroup)
            }
            HStack {
                Spacer()
                Button("Cancel") { model.sharing = nil }.keyboardShortcut(.cancelAction)
                Button("Send") { model.sharing = nil; model.upload(urls, to: deviceRoot + dest) }
                    .keyboardShortcut(.defaultAction).disabled(ready.isEmpty || model.busy != nil)
            }
        }
        .padding(20).frame(width: 420)
        .task { bytes = await bg { urls.reduce(0) { $0 + Transfers.localSize($1) } } }
    }
}

/// The bar under a running copy: how much, how fast, and about how long is left.
struct TransferProgress: View {
    let t: Transfers.Snapshot
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: t.fraction)
            Text(t.summary).font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
        .frame(width: 300)
        .accessibilityElement(children: .combine)
    }
}

extension Transfers.Snapshot {
    /// "120 MB of 1.2 GB · 12 MB/s · About 2 min left"
    var summary: String {
        let b = { (n: Int64) in ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        var parts = [String(localized: "\(b(done)) of \(b(total))")]
        if speed > 0 { parts.append(String(localized: "\(b(Int64(speed)))/s")) }
        if let r = remaining {
            let left = Duration.seconds(r < 60 ? max(1, r.rounded()) : (r / 60).rounded() * 60)
                .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
            parts.append(String(localized: "About \(left) left"))
        }
        return parts.joined(separator: " · ")
    }
}

/// Shown while no phone is open: each step ticks itself off as NaruDrop sees it happen, then a few tips.
struct SetupGuide: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        let usb = model.devices.filter { !$0.wireless }
        let adbOK = ADB.path != nil, seen = !usb.isEmpty, ready = model.devices.contains(where: \.ready)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Connect your Android phone").font(.title2.bold())
                    Text("Three steps, the first time only. Each one ticks itself off.").foregroundStyle(.secondary)
                }
                GuideStep(1, "Get adb, Android's connection tool", done: adbOK, current: !adbOK) {
                    if let b = model.busy, !adbOK {
                        HStack { ProgressView().controlSize(.small); Text(b) }
                    } else {
                        Text("NaruDrop downloads it from Google by itself. It needs the internet once.")
                        Button("Install adb") { Task { await model.ensureADB() } }
                    }
                }
                GuideStep(2, "Turn on USB debugging on the phone", done: seen || ready, current: adbOK && !seen && !ready) {
                    Text("1. Settings → About phone → Software information → tap **Build number** 7 times.")
                    Text("2. Back in Settings → **Developer options** → turn on **USB debugging**.")
                    Text("Menu names differ a little by phone maker.").font(.caption).foregroundStyle(.secondary)
                }
                GuideStep(3, "Plug in the cable and tap Allow on the phone", done: ready, current: seen && !ready) {
                    if usb.contains(where: { $0.state == "unauthorized" }) {
                        Label("The phone is asking now. Tick **Always allow from this computer**, then tap **Allow**.", systemImage: "hand.tap.fill")
                            .foregroundStyle(.orange)
                    } else {
                        Text("When the phone asks “Allow USB debugging?”, tick **Always allow from this computer** and tap **Allow**.")
                        Text("Nothing on the phone? Unplug the cable, unlock the phone and plug it in again.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button("No cable? Connect Wirelessly…") { model.showGuide = false; model.showWireless = true }
                    .buttonStyle(.link).disabled(!adbOK)
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("Once it's connected").font(.headline)
                    Label("Drag photos to the Mac panel or Finder to copy them to the Mac.", systemImage: "arrow.down.doc")
                    Label("Drop Mac files on the phone side to send them to the phone.", systemImage: "arrow.up.doc")
                    Label("Press Space to preview, ⌘⌫ to delete. Deleted items wait 30 days in NaruDrop Trash.", systemImage: "eye")
                    Label("Moved photos to an external drive? **Photos ▾ → Check Backup…** in the Mac panel then clears just the ones that are safe.", systemImage: "checkmark.shield")
                    HStack {
                        Label("In Finder, **Share → NaruDrop** sends files to the phone.", systemImage: "square.and.arrow.up")
                        Button("Turn On…") { ShareMenu.openSettings() }.buttonStyle(.link)
                    }
                }
                .foregroundStyle(.secondary)
            }
            .padding(28).frame(maxWidth: 560, alignment: .leading).frame(maxWidth: .infinity)
        }
    }
}

struct GuideStep<Content: View>: View {
    let n: Int, title: LocalizedStringKey, done: Bool, current: Bool
    @ViewBuilder let content: Content
    init(_ n: Int, _ title: LocalizedStringKey, done: Bool, current: Bool, @ViewBuilder content: () -> Content) {
        (self.n, self.title, self.done, self.current, self.content) = (n, title, done, current, content())
    }
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : current ? "\(n).circle.fill" : "\(n).circle")
                .font(.title2).foregroundStyle(done ? Color.green : current ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline).foregroundStyle(done || current ? .primary : .secondary)
                if !done { VStack(alignment: .leading, spacing: 6) { content }.opacity(current ? 1 : 0.6) } // finished steps fold away
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(done ? Text("Done") : Text(""))
    }
}

/// A sidebar heading that folds its section away on click, with the arrow always showing (the system one hides until hover).
struct FoldHeader<Title: View>: View {
    @Binding var open: Bool
    @ViewBuilder let title: Title
    var body: some View {
        Button { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } } label: {
            HStack {
                title
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .rotationEffect(.degrees(open ? 90 : 0))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(open ? Text("Expanded") : Text("Collapsed"))
        .help(open ? "Collapse" : "Expand")
    }
}

/// How full the phone's storage is: "48 GB free of 231 GB" over a bar.
struct StorageBar: View {
    let volume: PhoneVolume
    var body: some View {
        let b = { (n: Int64) in ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        let used = Double(volume.total - volume.free) / Double(volume.total)
        VStack(alignment: .leading, spacing: 3) {
            ProgressView(value: used).tint(used > 0.9 ? .red : Side.phone)
            Text(volume.isSD ? "SD card: \(b(volume.free)) free of \(b(volume.total))" : "\(b(volume.free)) free of \(b(volume.total))")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .padding(.top, 4)
        .accessibilityElement(children: .combine)
    }
}

struct SidebarRow<Trailing: View>: View {
    let title: LocalizedStringKey, icon: String, current: Bool, action: () -> Void
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack {
            Button(action: action) {
                Label(title, systemImage: icon).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            trailing
        }
        .fontWeight(current ? .semibold : .regular)
        .listRowBackground(current ? RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.18)).padding(.horizontal, 10) : nil)
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

extension SidebarRow where Trailing == EmptyView {
    init(title: LocalizedStringKey, icon: String, current: Bool, action: @escaping () -> Void) {
        self.init(title: title, icon: icon, current: current, action: action) { EmptyView() }
    }
}

/// Pairing by QR code works like Android Studio's: the phone scans a Wi-Fi-style code, then advertises a
/// pairing service with that name over mDNS, and the Mac pairs with it using the code's password.
struct QRPairing {
    let name: String
    let password: String
    var payload: String { "WIFI:T:ADB;S:\(name);P:\(password);;" }
    static func random(_ n: Int) -> String { String((0..<n).map { _ in "abcdefghjkmnpqrstuvwxyz23456789".randomElement()! }) }

    // Made once: the sheet redraws every few seconds while it polls.
    let image: NSImage?

    init() {
        let (name, password) = ("narudrop-" + Self.random(6), Self.random(10))
        self.name = name
        self.password = password
        image = Self.render("WIFI:T:ADB;S:\(name);P:\(password);;")
    }

    static func render(_ payload: String) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(payload.utf8)
        guard let ci = f.outputImage, let cg = CIContext().createCGImage(ci, from: ci.extent) else { return nil }
        return NSImage(cgImage: cg, size: ci.extent.size)
    }
}

struct WirelessSheet: View {
    enum Method: String, CaseIterable { case qr = "QR Code", code = "Pairing Code", usb = "USB Cable" }
    @EnvironmentObject var model: AppModel
    @State private var method: Method
    @State private var qr = QRPairing()
    @State private var qrPairing = false
    @State private var pairAddr = ""
    @State private var code = ""
    @State private var connectAddr = ""

    var usbPhone: Device? { model.devices.first { $0.ready && !$0.wireless } }

    init(model: AppModel) { _method = State(initialValue: model.devices.contains { $0.ready && !$0.wireless } ? .usb : .qr) }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $method) {
                ForEach(Method.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().padding([.horizontal, .top])
            Form {
                switch method {
                case .qr:
                    Section {
                        HStack {
                            Spacer()
                            if let img = qr.image {
                                Image(nsImage: img).interpolation(.none).resizable().frame(width: 190, height: 190)
                                    .padding(10).background(.white, in: RoundedRectangle(cornerRadius: 8))
                            }
                            Spacer()
                        }
                        HStack { ProgressView().controlSize(.small); Text(qrPairing ? "Pairing…" : "Waiting for the phone to scan…") }
                            .foregroundStyle(.secondary)
                    } footer: {
                        Text("On the phone: Developer options → Wireless debugging → Pair device with QR code, then scan this code. The phone and the Mac must be on the same Wi-Fi.\n\nYou only pair once. Next time, turning on Wireless debugging on the phone connects by itself.").foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .code:
                    Section {
                        TextField("IP address and port", text: $pairAddr, prompt: Text("e.g. \("192.168.0.10:41234")"))
                        TextField("Pairing code", text: $code, prompt: Text("6 digits on the phone"))
                        Button("Pair") { model.pair(pairAddr, code) }
                            .disabled(pairAddr.isEmpty || code.isEmpty || model.busy != nil)
                    } footer: {
                        Text("On the phone: Developer options → Wireless debugging → Pair device with pairing code. The address fills in by itself when the Mac finds the phone.").foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Section {
                        TextField("IP address and port", text: $connectAddr, prompt: Text("e.g. \("192.168.0.10:37000")"))
                        Button("Connect") { model.connect(connectAddr) }
                            .disabled(connectAddr.isEmpty || model.busy != nil)
                    } header: {
                        Text("Connect a paired phone")
                    } footer: {
                        Text("Use the IP address and port shown at the top of Wireless debugging.").foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .usb:
                    Section {
                        if let d = usbPhone {
                            Button("Switch \(d.model) to Wi-Fi") { model.switchToWireless(d.serial) }.disabled(model.busy != nil)
                        } else {
                            Label("No phone is connected by USB. Plug one in with USB debugging on.", systemImage: "cable.connector")
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("Phone connected by USB")
                    } footer: {
                        Text("Keep the phone and the Mac on the same Wi-Fi. You can unplug the cable afterwards.").foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                if let b = model.busy { ProgressView().controlSize(.small); Text(b) }
                Spacer()
                Button("Close") { model.showWireless = false }.keyboardShortcut(.cancelAction)
            }
            .padding()
        }
        .frame(width: 460, height: 480)
        .alert(Text(model.errorTitle ?? String(localized: "Error")),
               isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil; model.errorTitle = nil } })) {
            Button("OK") {}
        } message: { Text(AppModel.explain(model.error ?? "")) }
        .onChange(of: model.error) { _, err in
            if err != nil, qrPairing { qr = QRPairing(); qrPairing = false } // failed: offer a fresh code
        }
        .onChange(of: model.devices) { old, new in
            let had = Set(old.filter { $0.ready && $0.wireless }.map(\.serial))
            if let d = new.first(where: { $0.ready && $0.wireless && !had.contains($0.serial) }) {
                model.serial = d.serial
                model.showWireless = false
            }
        }
        .task { // watch mDNS for the phone: a QR scan pairs at once; a code pairing fills in the address
            while !Task.isCancelled {
                let services = await bg { ADB.mdnsServices() }.filter { $0.type.hasPrefix("_adb-tls-pairing") }
                if !qrPairing, model.busy == nil, let s = services.first(where: { $0.name == qr.name }) {
                    qrPairing = true
                    model.pair(s.addr, qr.password)
                }
                if pairAddr.isEmpty, let s = services.first(where: { $0.name != qr.name }) { pairAddr = s.addr }
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }
}

/// Files in a Mac folder or external drive. Drop phone items here to copy them in; drag these onto the
/// phone side (or press Send to Phone) to upload.
/// Each side keeps one color everywhere: green for the phone, blue for the Mac.
enum Side {
    static let phone = Color(red: 0.11, green: 0.60, blue: 0.32)
    static let phoneFill = Color(red: 0.11, green: 0.50, blue: 0.28) // behind white text: 5:1 (phone is 3.7:1); phone stays brighter for text on dark
    static let mac = Color.blue
}

/// Says which phone and folder the left side shows, and sends picked files to the Mac panel.
struct PhoneHeader: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: model.devices.first { $0.serial == model.serial }?.wireless == true ? "wifi" : "iphone").foregroundStyle(Side.phone)
            Text(model.serial == nil ? String(localized: "Phone") : model.deviceName).font(.headline).fixedSize()
            if model.serial == nil || model.showTrash {
                Text(model.serial == nil ? "Not connected" : "NaruDrop Trash").foregroundStyle(.secondary).lineLimit(1)
            } else {
                PathBar(path: model.path) { model.open($0) }
            }
            Spacer(minLength: 8)
            if model.serial != nil && !model.showTrash && !model.loading { // while loading, "0 of 33" would say the files are gone
                Text(!model.selection.isEmpty ? "\(model.selection.count) selected"
                     : model.query.isEmpty ? "\(model.files.count) items" : "\(model.shown.count) of \(model.files.count) items")
                    .foregroundStyle(.secondary).monospacedDigit().fixedSize()
            }
            if model.macDir != nil && !model.showTrash {
                Button { model.copyToMac() } label: {
                    Label(model.selection.isEmpty ? "Send to Mac" : "Send \(model.selection.count) to Mac", systemImage: "arrow.right").monospacedDigit()
                }
                    .buttonStyle(.borderedProminent).tint(model.selection.isEmpty ? Color(nsColor: .controlColor) : Side.mac).controlSize(.small).fixedSize() // coloured by where files go; plain when off, since a disabled tinted button still looks pressable
                    .disabled(model.selection.isEmpty)
            }
        }
        .padding(8)
        .background(Side.phone.opacity(0.16))
    }
}

/// The phone folder as clickable steps: Internal Storage › DCIM › Camera. Long paths keep the first and last two.
struct PathBar: View {
    let path: String
    let open: (String) -> Void
    var body: some View {
        let all = Self.crumbs(path)
        // Narrow header: drop the middle, then everything but the open folder.
        ViewThatFits(in: .horizontal) {
            steps(all)
            if all.count > 2 { steps([all[0], ("…", nil), all[all.count - 1]]) }
            steps([all[all.count - 1]]).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func steps(_ crumbs: [(name: String, path: String?)]) -> some View {
        HStack(spacing: 3) {
            ForEach(Array(crumbs.enumerated()), id: \.offset) { i, c in
                if i > 0 { Image(systemName: "chevron.compact.right").font(.caption).foregroundStyle(.tertiary) }
                if let p = c.path, i < crumbs.count - 1 {
                    Button(c.name) { open(p) }.buttonStyle(.plain).foregroundStyle(.secondary).help(p)
                } else { // the open folder, or "…"
                    Text(c.name).foregroundStyle(c.path == nil ? .tertiary : .primary)
                }
            }
        }
        .lineLimit(1)
        .fixedSize(horizontal: crumbs.count > 1, vertical: false) // a lone folder name may still truncate
    }

    /// Steps from Internal Storage down to `path`; a nil path is the "…" standing in for skipped folders.
    static func crumbs(_ path: String) -> [(name: String, path: String?)] {
        // An SD card is /storage/XXXX-XXXX; everything else counts from internal storage.
        let sd = !path.hasPrefix(deviceRoot) && path.hasPrefix("/storage/")
        let root = sd ? "/" + path.split(separator: "/").prefix(2).joined(separator: "/") : deviceRoot
        let parts = path.hasPrefix(root) ? path.dropFirst(root.count).split(separator: "/").map(String.init) : []
        var all: [(name: String, path: String?)] = [(String(localized: sd ? "SD Card" : "Internal Storage"), root)]
        for (i, n) in parts.enumerated() { all.append((n, root + "/" + parts[...i].joined(separator: "/"))) }
        return all.count > 4 ? [all[0], ("…", nil)] + all.suffix(2) : all
    }
}

/// The phone's NaruDrop trash: restore items to where they were, or empty them for good.
struct TrashView: View {
    @EnvironmentObject var model: AppModel
    @State private var picked = Set<String>()
    @State private var confirmEmpty = false
    var chosen: [TrashItem] { model.trash.filter { picked.contains($0.id) } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Items are deleted for good \(ADB.trashDays) days after they're moved here.").foregroundStyle(.secondary)
                Spacer()
                Button("Restore", systemImage: "arrow.uturn.backward") { model.restore(chosen); picked = [] }.disabled(chosen.isEmpty)
                Button("Empty Trash…", role: .destructive) { confirmEmpty = true }.disabled(model.trash.isEmpty)
            }
            .padding(8)
            Divider()
            if model.trash.isEmpty {
                ContentUnavailableView("The trash is empty", systemImage: "trash", description: Text("Deleted items wait here for 30 days."))
                    .frame(maxHeight: .infinity) // keeps the button row at the top
            } else {
                List(model.trash, selection: $picked) { t in
                    HStack {
                        ThumbView(file: t.file, size: 32, store: model.thumbs)
                        VStack(alignment: .leading) {
                            Text(t.name).lineLimit(1)
                            Text(t.folder.replacingOccurrences(of: deviceRoot, with: String(localized: "Internal Storage")))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                        }
                        Spacer()
                        Text(t.isDir ? "—" : ByteCountFormatter.string(fromByteCount: t.size, countStyle: .file)).foregroundStyle(.secondary)
                        Text("\(t.daysLeft) days left").foregroundStyle(.secondary).monospacedDigit().frame(width: 80, alignment: .trailing)
                    }
                }
            }
        }
        .confirmationDialog("Empty the trash? \((picked.isEmpty ? model.trash : chosen).count) item(s) will be deleted for good.",
                            isPresented: $confirmEmpty) {
            Button("Empty", role: .destructive) { model.emptyTrash(picked.isEmpty ? model.trash : chosen); picked = [] }
        } message: { Text("This can't be undone.") }
    }
}

/// Finds photos and videos on the phone that are already, byte for byte, in the Mac panel's folder (under any
/// name or subfolder), moves those phone copies to the trash, and offers to free the space at once.
struct BackupCheckSheet: View {
    @EnvironmentObject var model: AppModel
    @State private var wholePhone = true
    @State private var status = ""
    @State private var result: BackupCheck.Result?
    @State private var stop = BackupCheck.Stop()
    @State private var moved: [RemoteFile]?

    func size(_ fs: [RemoteFile]) -> String { ByteCountFormatter.string(fromByteCount: fs.reduce(0) { $0 + $1.size }, countStyle: .file) }

    /// Backed-up files to clean up, minus the recent ones kept on the phone.
    var toMove: [RemoteFile] {
        guard let r = result else { return [] }
        guard model.keepRecentDays > 0 else { return r.backedUp }
        let cutoff = Date.now.addingTimeInterval(-Double(model.keepRecentDays) * 86_400)
        return r.backedUp.filter { $0.mtime < cutoff }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Check Backup").font(.title2.bold())
            if let moved { cleanedUp(moved) } else { checking }
        }
        .padding(20)
        .frame(width: 540, height: 470) // fits a small window
        .task(id: wholePhone) {
            stop.on = true // a check for the other choice
            let s = BackupCheck.Stop()
            stop = s
            result = nil
            let r = await model.checkBackup(wholePhone: wholePhone, stop: s) { status = $0 }
            if !Task.isCancelled { result = r }
        }
        .onDisappear { stop.on = true }
    }

    @ViewBuilder var checking: some View {
        Grid(alignment: .leading, verticalSpacing: 6) {
            GridRow {
                Label(model.deviceName, systemImage: "iphone").foregroundStyle(Side.phone)
                Picker("", selection: $wholePhone) {
                    Text("All photos and videos").tag(true)
                    Text(model.selection.isEmpty ? String(localized: "This folder") : String(localized: "\(model.selection.count) selected")).tag(false)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .help(model.path.replacingOccurrences(of: deviceRoot, with: String(localized: "Internal Storage")))
            }
            GridRow {
                Label("My Mac", systemImage: "laptopcomputer").foregroundStyle(Side.mac)
                Text((model.macDir?.path ?? "") + " " + String(localized: "(and subfolders)")).lineLimit(1).truncationMode(.middle)
            }
        }
        .font(.callout)
        Divider()
        if let r = result {
            let ids = Set(toMove.map(\.id))
            ScrollView { VStack(alignment: .leading, spacing: 12) { // opened lists scroll instead of pushing the buttons off
            ResultRow(icon: "checkmark.circle.fill", color: .green, title: "Backed up: \(toMove.count) · \(size(toMove))",
                      note: "The same content is on the Mac, even under another name or folder.", files: toMove)
            if toMove.count < r.backedUp.count {
                ResultRow(icon: "clock", color: .blue, title: "Kept on the phone: \(r.backedUp.count - toMove.count)",
                          note: "Backed up, but from the last \(model.keepRecentDays) days.", files: r.backedUp.filter { !ids.contains($0.id) })
            }
            ResultRow(icon: "exclamationmark.triangle.fill", color: .orange, title: "Different content: \(r.differs.count)",
                      note: "A file with this name is on the Mac, but its content differs (edited or converted). Left alone.", files: r.differs)
            ResultRow(icon: "xmark.circle", color: .secondary, title: "Not on the Mac: \(r.missing.count)", note: "Left alone.", files: r.missing)
            }.frame(maxWidth: .infinity, alignment: .leading) }
        } else {
            HStack { ProgressView().controlSize(.small); Text(status) }
            Spacer()
        }
        Picker("Keep recent ones on the phone:", selection: $model.keepRecentDays) {
            Text("Off").tag(0)
            ForEach([7, 30, 90], id: \.self) { Text("\($0) days").tag($0) }
        }
        .fixedSize()
        if model.macDir?.path.hasPrefix("/Volumes/") == true {
            Toggle("Check again when this drive is plugged in", isOn: $model.autoBackupCheck)
        }
        HStack {
            Spacer()
            Button(result == nil ? LocalizedStringKey("Cancel") : "Close") { model.showBackupCheck = false }.keyboardShortcut(.cancelAction)
            // No Return shortcut: a stray Return while reading the results shouldn't clear the phone.
            Button("Move \(toMove.count) to Trash", role: .destructive) {
                let m = toMove
                model.moveToTrash(m) { moved = m }
            }
            .buttonStyle(.borderedProminent).disabled(toMove.isEmpty || model.busy != nil)
        }
        Text("They stay in the phone's NaruDrop trash for 30 days, so you can restore them.").font(.caption).foregroundStyle(.secondary)
    }

    /// After the move: the copies are verified on the Mac, so offer to free the phone's space now.
    @ViewBuilder func cleanedUp(_ m: [RemoteFile]) -> some View {
        Label("Moved \(m.count) item(s) to the NaruDrop trash.", systemImage: "checkmark.circle.fill").font(.headline).foregroundStyle(.green)
        Text("They're backed up on the Mac, so you can also delete them from the trash now and free \(size(m)) on the phone. Otherwise they're deleted in 30 days.")
            .fixedSize(horizontal: false, vertical: true)
        Spacer()
        HStack {
            Spacer()
            Button("Keep for 30 Days") { model.showBackupCheck = false }.keyboardShortcut(.cancelAction)
            Button("Delete Now", role: .destructive) { model.emptyTrash(from: Set(m.map(\.path))) { model.showBackupCheck = false } }
                .disabled(model.busy != nil)
        }
    }

    struct ResultRow: View {
        let icon: String, color: Color, title: LocalizedStringKey, note: LocalizedStringKey, files: [RemoteFile]
        var body: some View {
            DisclosureGroup {
                ScrollView { VStack(alignment: .leading) { ForEach(files) { Text($0.name).font(.caption) } }.frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 90)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Label(title, systemImage: icon).foregroundStyle(color).font(.headline)
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
            .disabled(files.isEmpty)
        }
    }
}

struct MacPane: View {
    @EnvironmentObject var model: AppModel
    @State private var targeted = false

    func actions(_ dir: URL, compact: Bool) -> some View {
        let n = model.macSelection.count
        return HStack(spacing: 6) {
            Menu {
                Button("Import New Photos") { model.importNew(to: dir) }.disabled(model.busy != nil)
                    .help("Copy photos and videos from the phone's DCIM that this folder doesn't have yet")
                Button("Check Backup…") { model.showBackupCheck = true }
                    .help("Find photos and videos on the phone that are already copied to the Mac panel's folder")
            } label: { Label("Photos", systemImage: "photo.on.rectangle") }
                .menuStyle(.borderlessButton).fixedSize().disabled(model.serial == nil)
            Button { model.upload(Array(model.macSelection)) } label: {
                if compact && n > 0 { // no room for the words, but keep how many go
                    Label { Text(verbatim: "\(n)") } icon: { Image(systemName: "arrow.left") }.labelStyle(.titleAndIcon).monospacedDigit()
                } else {
                    Label(n == 0 ? "Send to Phone" : "Send \(n) to Phone", systemImage: "arrow.left").monospacedDigit()
                }
            }
                .accessibilityLabel(n == 0 ? Text("Send to Phone") : Text("Send \(n) to Phone"))
                .buttonStyle(.borderedProminent).tint(model.macSelection.isEmpty || model.serial == nil || model.showTrash ? Color(nsColor: .controlColor) : Side.phoneFill).controlSize(.small)
                .fixedSize().disabled(model.macSelection.isEmpty || model.serial == nil || model.showTrash)
                .help("Send to Phone")
        }
    }

    var body: some View {
        let dir = model.macDir ?? FileManager.default.homeDirectoryForCurrentUser
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button("Up", systemImage: "arrow.up") { model.openMac(dir.deletingLastPathComponent()) }.labelStyle(.iconOnly)
                    .disabled(dir.path == "/").help("Up")
                let onDrive = dir.path.hasPrefix("/Volumes/")
                Image(systemName: onDrive ? "externaldrive.fill" : "laptopcomputer").foregroundStyle(Side.mac)
                Text(onDrive ? LocalizedStringKey(FileManager.default.displayName(atPath: dir.pathComponents.prefix(3).joined(separator: "/"))) : "My Mac")
                    .font(.headline).fixedSize()
                Text(FileManager.default.displayName(atPath: dir.path)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer()
                // Narrow panel: keep the icons, drop the words (tooltips still say what they do), so Up and Refresh stay on screen.
                ViewThatFits(in: .horizontal) {
                    actions(dir, compact: false).labelStyle(.titleAndIcon)
                    actions(dir, compact: true).labelStyle(.iconOnly)
                }
                Button("Refresh", systemImage: "arrow.clockwise") { model.loadMac() }.labelStyle(.iconOnly).help("Refresh")
            }
            .buttonStyle(.borderless)
            .padding(8)
            .background(Side.mac.opacity(0.16))
            Divider()
            List(model.macFiles, id: \.self, selection: $model.macSelection) { u in
                HStack {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: u.path)).resizable().frame(width: 20, height: 20)
                    Text(u.lastPathComponent).lineLimit(1)
                    Spacer()
                    if !u.hasDirectoryPath, let size = try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)).foregroundStyle(.secondary)
                    }
                }
                // draggable, not onDrag/tap gestures: those swallow List's own click-to-select and double-click.
                .draggable(u)
            }
            .contextMenu(forSelectionType: URL.self) { urls in
                Button("Send to Phone") { model.upload(Array(urls)) }.disabled(model.serial == nil)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(Array(urls)) }
            } primaryAction: { urls in
                if let u = urls.first { model.openOnMac(u) }
            }
            .overlay { if targeted { RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 3).padding(2) } }
            .onDrop(of: [.fileURL, .folder, .data], isTargeted: $targeted) { model.receiveOnMac($0); return true }
            .onChange(of: model.macSelection) { _, sel in if !sel.isEmpty { model.activePane = .mac } }
        }
    }
}

struct ThumbView: View {
    let file: RemoteFile
    let size: CGFloat
    @ObservedObject var store: ThumbnailStore

    var body: some View {
        Group {
            if let img = store.images[ThumbnailStore.key(file)] {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: size > 40 ? 6 : 3))
                    .overlay {
                        if file.kind == .video {
                            Image(systemName: "play.circle.fill").font(.system(size: size * 0.3)).foregroundStyle(.white).shadow(radius: 2)
                        } else if ThumbnailStore.docExts.contains(file.ext) { // a white page would melt into the background
                            RoundedRectangle(cornerRadius: size > 40 ? 6 : 3).strokeBorder(.quaternary)
                        }
                    }
            } else {
                Image(systemName: file.icon).resizable().aspectRatio(contentMode: .fit)
                    .padding(size * 0.18).foregroundStyle(file.isDir ? Color.accentColor : .secondary)
            }
        }
        .frame(width: size, height: size)
        // Not onAppear: a refresh, or a file changed under the same name, must ask again for a tile already shown.
        .task(id: "\(store.generation)|\(ThumbnailStore.key(file))") { store.request(file) }
    }
}

struct GridBrowser: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 12)], spacing: 12, pinnedViews: .sectionHeaders) {
                ForEach(model.sections) { s in Section { ForEach(s.files) { f in
                    let sel = model.selection.contains(f.id)
                    VStack(spacing: 4) {
                        ThumbView(file: f, size: 100, store: model.thumbs)
                        Text(Self.wrappable(f.name)).font(.caption).lineLimit(2).truncationMode(.middle).multilineTextAlignment(.center)
                            .accessibilityLabel(f.name)
                            .padding(.horizontal, 4).background(sel ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(sel ? .white : .primary)
                    }
                    .padding(6)
                    .background(sel ? Color.secondary.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 8))
                    .fileItem(f, model: model)
                } } header: { SectionHeader(section: s) } }
            }
            .padding()
            .dragsSelection(model)
        }
        // Same sums as .adaptive(minimum: 120) with 12 between tiles and 16 padding each side, for ↑ and ↓.
        .onGeometryChange(for: Int.self) { max(1, Int(($0.size.width - 32 + 12) / 132)) } action: { model.columns = $0 }
        .onChange(of: model.cursor) { _, id in if let id { proxy.scrollTo(id) } }
        .id(model.path) // new folder starts at the top
        .focusable() // Tab reaches the files; the system ring shows it's here
        .arrowKeys(model) // on the scroll view itself, or it takes the arrows to scroll
        // Copy also puts the phone paths on the Mac clipboard as text; Paste is enabled while that text is there.
        .onCopyCommand { model.copySelection(); return model.clipboard.isEmpty ? [] : [NSItemProvider(object: model.clipboardText as NSString)] }
        .onPasteCommand(of: [.plainText]) { _ in model.paste(move: false) }
        .onCommand(#selector(NSResponder.selectAll(_:))) { model.selection = Set(model.shown.map(\.id)) }
        }
    }
}

extension GridBrowser {
    /// Lets a long name like IMG_20261201_sample.png wrap after "_" or "-" instead of mid-word.
    static func wrappable(_ name: String) -> String {
        name.replacingOccurrences(of: "_", with: "_\u{200B}").replacingOccurrences(of: "-", with: "-\u{200B}")
    }
}

struct SectionHeader: View {
    let section: FileSection
    var body: some View {
        if !section.title.isEmpty {
            HStack {
                Text(section.title).font(.headline)
                Text("\(section.files.count)").foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(.bar)
        }
    }
}

/// Plain rows instead of Table: Table's own row dragging never delivers files to Finder.
struct ListBrowser: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
        // Same frames as the rows below, so each title sits over its column. Click to sort; again to flip.
        HStack {
            column("Name", .name).padding(.leading, 40).frame(minWidth: 160, alignment: .leading).layoutPriority(1)
            Spacer()
            column("Size", .size).frame(minWidth: 0, maxWidth: 90, alignment: .trailing)
            column("Date Modified", .date).frame(minWidth: 0, maxWidth: 170, alignment: .trailing)
        }
        .font(.caption).padding(.horizontal, 18).padding(.vertical, 4)
        Divider()
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(spacing: 0, pinnedViews: .sectionHeaders) {
                ForEach(model.sections) { s in Section { ForEach(s.files) { f in
                    let sel = model.selection.contains(f.id)
                    HStack {
                        ThumbView(file: f, size: 32, store: model.thumbs)
                        // The name keeps its room when the Mac panel makes this side narrow; size and date shrink first.
                        Text(f.name).lineLimit(1).frame(minWidth: 120, alignment: .leading).layoutPriority(1)
                        Spacer()
                        Text(f.isDir ? "—" : ByteCountFormatter.string(fromByteCount: f.size, countStyle: .file)).lineLimit(1)
                            .frame(minWidth: 0, maxWidth: 90, alignment: .trailing)
                        Text(f.mtime, format: .dateTime.year().month().day().hour().minute()).lineLimit(1)
                            .frame(minWidth: 0, maxWidth: 170, alignment: .trailing)
                    }
                    .foregroundStyle(sel ? .white : .primary)
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .background(sel ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 5))
                    .fileItem(f, model: model)
                } } header: { SectionHeader(section: s) } }
            }
            .padding(8)
            .dragsSelection(model)
        }
        .onAppear { model.columns = 1 }
        .onChange(of: model.cursor) { _, id in if let id { proxy.scrollTo(id) } }
        .id(model.path)
        .focusable() // Tab reaches the files; the system ring shows it's here
        .arrowKeys(model) // on the scroll view itself, or it takes the arrows to scroll
        // Copy also puts the phone paths on the Mac clipboard as text; Paste is enabled while that text is there.
        .onCopyCommand { model.copySelection(); return model.clipboard.isEmpty ? [] : [NSItemProvider(object: model.clipboardText as NSString)] }
        .onPasteCommand(of: [.plainText]) { _ in model.paste(move: false) }
        .onCommand(#selector(NSResponder.selectAll(_:))) { model.selection = Set(model.shown.map(\.id)) }
        }
        }
    }

    private func column(_ title: LocalizedStringKey, _ key: SortKey) -> some View {
        let on = model.sort == key
        return Button { if on { model.ascending.toggle() } else { model.sort = key } } label: {
            HStack(spacing: 2) {
                Text(title).fontWeight(on ? .semibold : .regular)
                if on { Image(systemName: model.ascending ? "chevron.up" : "chevron.down").imageScale(.small) }
            }
        }
        .buttonStyle(.plain).foregroundStyle(on ? .primary : .secondary).lineLimit(1)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

extension View {
    /// ↑↓←→ move the selection (⇧ stretches it) and ⌘↓ opens it, as in Finder.
    func arrowKeys(_ model: AppModel) -> some View {
        onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
            if press.key == .downArrow && press.modifiers.contains(.command) { return model.openSelection() ? .handled : .ignored }
            // Arrow keys always carry the function and keypad flags on a Mac; only ⇧ may be added. (⌘↑ is Up, in the toolbar.)
            guard press.modifiers.subtracting([.shift, .function, .numericPad]).isEmpty else { return .ignored }
            let dir: AppModel.Step = press.key == .upArrow ? .up : press.key == .downArrow ? .down : press.key == .leftArrow ? .left : .right
            if !model.grid && (dir == .left || dir == .right) { return .ignored } // one column: nothing beside
            return model.move(dir, extend: press.modifiers.contains(.shift)) != nil ? .handled : .ignored
        }
    }

    /// Click selects, ⌘-click toggles, double-click opens, right-click menu, drag out to Finder.
    func fileItem(_ f: RemoteFile, model: AppModel) -> some View {
        contentShape(Rectangle())
            .onTapGesture { model.click(f) }
            // SwiftUI matches ⌘ and ⇧ on the click itself (reading NSEvent flags later misses them).
            .highPriorityGesture(TapGesture().modifiers(.command).onEnded { model.click(f, command: true) })
            .highPriorityGesture(TapGesture().modifiers(.shift).onEnded { model.click(f, shift: true) })
            .simultaneousGesture(TapGesture(count: 2).onEnded { model.activate(f) })
            .contextMenu { FileMenu(file: f) }
            .dragSource(f, model: model)
            // The tile's image and name read as one item (the image alone said "Move", from the drag); taps aren't buttons to VoiceOver.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(f.name)
            .accessibilityValue(f.isDir ? String(localized: "Folder") : ByteCountFormatter.string(fromByteCount: f.size, countStyle: .file))
            .accessibilityAddTraits(model.selection.contains(f.id) ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { model.click(f) }
            .accessibilityAction(named: f.isDir ? Text("Open") : Text("Quick Look")) { model.activate(f) }
            .accessibilityAction(named: Text("Send to Mac…")) { model.click(f); model.download() }
    }

    @ViewBuilder func dragSource(_ f: RemoteFile, model: AppModel) -> some View {
        if #available(macOS 26, *) { draggable(containerItemID: f.id) } else { onDrag { model.dragProvider(f) } }
    }

    /// Dragging a selected item carries every selected item (macOS 26+; older macOS drags one).
    @ViewBuilder func dragsSelection(_ model: AppModel) -> some View {
        if #available(macOS 26, *) {
            let serial = model.serial ?? ""
            dragContainer(for: DragFile.self) { ids in
                model.shown.filter { ids.contains($0.id) }.map { DragFile(file: $0, serial: serial) }
            }
            .dragContainerSelection(model.shown.map(\.id).filter { model.selection.contains($0) })
        } else { self }
    }
}

struct DragFile: Transferable, Identifiable {
    let file: RemoteFile, serial: String
    var id: String { file.id }
    static var transferRepresentation: some TransferRepresentation {
        // Same types as dragProvider: public.folder for folders, plain data for files.
        FileRepresentation(exportedContentType: .folder) { SentTransferredFile(try AppModel.pullForDrag($0.serial, $0.file)) }
            .exportingCondition { $0.file.isDir }
            .suggestedFileName { $0.file.name }
        FileRepresentation(exportedContentType: .data) { SentTransferredFile(try AppModel.pullForDrag($0.serial, $0.file)) }
            .exportingCondition { !$0.file.isDir }
            .suggestedFileName { $0.file.name }
    }
}

struct FileMenu: View {
    @EnvironmentObject var model: AppModel
    let file: RemoteFile
    var body: some View {
        Button(file.isDir ? LocalizedStringKey("Open") : "Quick Look") { model.activate(file) }
        Button("Rename…") { _ = model.beginRename(file) }
        Button("Copy") {
            if !model.selection.contains(file.id) { model.selection = [file.id] }
            model.copySelection()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(model.clipboardText, forType: .string)
        }
        if !model.clipboard.isEmpty { // on a folder: into that folder; on a file: into the open folder
            let into = file.isDir ? file.path : nil
            let blocked = AppModel.intoItself(model.clipboard, into ?? model.path)
            Button(file.isDir ? "Paste \(model.clipboard.count) Item(s) into “\(file.name)”" : "Paste \(model.clipboard.count) Item(s) Here") { model.paste(move: false, into: into) }
                .disabled(blocked)
            Button(file.isDir ? "Move \(model.clipboard.count) Item(s) into “\(file.name)”" : "Move \(model.clipboard.count) Item(s) Here") { model.paste(move: true, into: into) }
                .disabled(blocked)
        }
        Button("Send to Mac…") {
            if !model.selection.contains(file.id) { model.selection = [file.id] }
            model.download()
        }
    }
}

enum SelfTest {
    static func run() {
        let d = ADB.parseDevices("* daemon started\nList of devices attached\nR5CT1 device usb:1-1 product:x model:SM_S918N device:dm3q\nZX1 unauthorized usb:2\n")
        assert(d.count == 2 && d[0].model == "SM S918N" && d[0].ready && !d[1].ready)

        let files = ADB.parseStat("4096|1700000000|directory|./Camera\n12345|1700000001|regular file|./my photo|1.jpg\nstat: bad\n", dir: "/storage/emulated/0/DCIM")
        assert(files.count == 2 && files[0].isDir && files[1].name == "my photo|1.jpg")
        assert(files[1].path == "/storage/emulated/0/DCIM/my photo|1.jpg" && files[1].kind == .image)
        assert(ADB.parseStat("", dir: "/x").isEmpty)

        // Real-time alerts: new photos from MediaStore, and which phones went away.
        let media = ADB.parseNewMedia("Row: 1 _id=9, date_added=1766130060, _display_name=b, c.jpg\nRow: 0 _id=8, date_added=1766130000, _display_name=a.jpg\nRow: 2 _id=10, date_added=1766130070, _display_name=NULL\nNo result found.\n")
        assert(media == [.init(id: 8, added: 1766130000, name: "a.jpg"), .init(id: 9, added: 1766130060, name: "b, c.jpg")])
        let usbPhone = Device(serial: "R3K", state: "device", model: "SM S931N"), wifiPhone = Device(serial: "10.0.0.2:5555", state: "device", model: "SM S931N")
        assert(Device.unplugged(old: [usbPhone], new: []) == [usbPhone])
        assert(Device.unplugged(old: [wifiPhone], new: [usbPhone]).isEmpty) // switched to USB, still here
        assert(Device.unplugged(old: [Device(serial: "Z", state: "unauthorized", model: "X")], new: []).isEmpty) // never usable

        let m = ADB.parseMediaRows("Row: 0 _id=42, _data=/storage/emulated/0/DCIM/a, b.jpg\nNo result found.\n", base: "content://media/external/images/media")
        assert(m["/storage/emulated/0/DCIM/a, b.jpg"] == "content://media/external/images/media/42/thumbnail")

        assert(shq("it's") == "'it'\\''s'")
        assert(ADB.parseWlanIP("3: wlan0: <UP>\n    inet 192.168.0.23/24 brd 192.168.0.255 scope global wlan0") == "192.168.0.23")
        assert(ADB.parseWlanIP("") == nil)
        let svc = ADB.parseMdns("List of discovered mdns services\nadb-R3CX-abc\t_adb-tls-pairing._tcp\t192.168.0.23:41234\n")
        assert(svc.count == 1 && svc[0].name == "adb-R3CX-abc" && svc[0].addr == "192.168.0.23:41234")
        assert(Device(serial: "192.168.0.23:5555", state: "device", model: "x").wireless)
        assert(Device(serial: "adb-R3CX-abc._adb-tls-connect._tcp", state: "device", model: "x").wireless)
        assert(!Device(serial: "R3CX", state: "device", model: "x").wireless)
        assert(Updater.isNewer("1.10.0", than: "1.9.2") && Updater.isNewer("1.6.1", than: "1.6") && !Updater.isNewer("1.6.0", than: "1.6.0"))
        assert(!Updater.isNewer("1.5.9", than: "1.6.0"))
        assert(!ADB.isGoogleSigned("/bin/ls") && !ADB.isGoogleSigned("/nonexistent")) // Apple-signed or missing: refused
        let snap = Transfers.Snapshot(done: 50, total: 100, started: Date() - 10) // 5 B/s, 50 B to go
        assert(snap.fraction == 0.5 && abs(snap.speed - 5) < 0.1 && abs((snap.remaining ?? 0) - 10) < 0.5)
        assert(AppModel.range(["a", "b", "c", "d"], from: "c", to: "a") == ["a", "b", "c"])
        let dirA = RemoteFile(path: "/s/A", name: "A", size: 0, mtime: .now, isDir: true)
        assert(AppModel.intoItself([dirA], "/s/A") && AppModel.intoItself([dirA], "/s/A/B") && !AppModel.intoItself([dirA], "/s/AB"))
        // Two groups of 5 and 2 in 3 columns: a b c / d e  |  f g
        let gs = [["a", "b", "c", "d", "e"], ["f", "g"]]
        assert(AppModel.step(gs, from: "b", .down, cols: 3) == "e" && AppModel.step(gs, from: "c", .down, cols: 3) == "e")
        assert(AppModel.step(gs, from: "e", .down, cols: 3) == "g" && AppModel.step(gs, from: "f", .up, cols: 3) == "d")
        assert(AppModel.step(gs, from: "g", .up, cols: 3) == "e" && AppModel.step(gs, from: "g", .down, cols: 3) == "g")
        assert(AppModel.step(gs, from: "e", .right, cols: 3) == "f" && AppModel.step(gs, from: "a", .left, cols: 3) == "a")
        assert(AppModel.step(gs, from: nil, .down, cols: 3) == "a" && AppModel.step(gs, from: "b", .down, cols: 1) == "c")
        assert(AppModel.explain("cp: /x: No space left on device").hasSuffix("cp: /x: No space left on device"))
        assert(AppModel.explain("cp: /x: No space left on device").count > 40 && AppModel.explain("뭔가") == "뭔가")
        assert(GridBrowser.wrappable("IMG_1-a.png") == "IMG_\u{200B}1-\u{200B}a.png")
        assert(AppModel.range(["a", "b"], from: nil, to: "b") == nil && AppModel.range(["a", "b"], from: "x", to: "b") == nil)
        let deep = PathBar.crumbs(deviceRoot + "/DCIM/Camera/2026/12")
        assert(deep.count == 4 && deep[1].path == nil && deep[3].path == deviceRoot + "/DCIM/Camera/2026/12" && deep[2].name == "2026")
        assert(PathBar.crumbs(deviceRoot).count == 1 && PathBar.crumbs(deviceRoot + "/DCIM")[1].path == deviceRoot + "/DCIM")
        let moving = Transfers()
        moving.batch(10) { moving.file(10, measure: { 4 }) {} }
        assert(moving.last == nil) // idle again once the batch ends
        let stopping = Transfers()
        stopping.batch(10) { stopping.cancel(); assert(stopping.cancelled) }
        stopping.batch(10) { assert(!stopping.cancelled) } // the next transfer starts fresh
        let c1 = AppModel.copyName("a.jpg", taken: ["a.jpg"]), c2 = AppModel.copyName("a.jpg", taken: ["a.jpg", c1.lowercased()])
        assert(c1 != "a.jpg" && c1.hasSuffix(".jpg") && c2 != c1 && c2.hasSuffix(".jpg")) // words depend on the Mac's language
        assert(!AppModel.copyName("Folder", taken: ["folder"]).contains("."))
        let vols = ADB.parseVolumes("/storage/ABCD-1234|1000|10\n/storage/emulated/0|231305216|48107840\nbad\n")
        assert(vols.count == 2 && !vols[0].isSD && vols[1].isSD && vols[0].free == 48107840 * 1024)
        let sdCrumbs = PathBar.crumbs("/storage/ABCD-1234/DCIM")
        assert(sdCrumbs.count == 2 && sdCrumbs[0].path == "/storage/ABCD-1234" && sdCrumbs[1].path == "/storage/ABCD-1234/DCIM")
        assert(AppModel.validName("사진 1.jpg") && !AppModel.validName("") && !AppModel.validName("a/b") && !AppModel.validName(".."))
        let rel = Updater.parse(Data(#"{"tag_name":"v1.7.0","html_url":"https://github.com/dubu-alt/NaruDrop/releases/tag/v1.7.0","assets":[{"browser_download_url":"https://github.com/dubu-alt/NaruDrop/releases/download/v1.7.0/NaruDrop-1.7.0.dmg"}]}"#.utf8))
        assert(rel?.version == "1.7.0" && rel?.dmg.lastPathComponent == "NaruDrop-1.7.0.dmg")
        assert(Updater.parse(Data(#"{"tag_name":"v9","html_url":"https://x","assets":[{"browser_download_url":"https://evil.example/NaruDrop.dmg"}]}"#.utf8)) == nil)
        let usbOff = Device(serial: "R3CX", state: "unauthorized", model: "R3CX"), usbOn = Device(serial: "R3CX", state: "device", model: "SM S931N")
        let wifi = Device(serial: "192.168.0.23:5555", state: "device", model: "SM S931N")
        assert(Device.plugged(old: [], new: [usbOff]) == [usbOff])          // plugged in, not allowed yet
        assert(Device.plugged(old: [usbOff], new: [usbOn]) == [usbOn])      // allowed on the phone
        assert(Device.plugged(old: [usbOn], new: [usbOn]).isEmpty)          // still there
        assert(Device.plugged(old: [], new: [wifi]).isEmpty)                // Wi-Fi isn't a plug-in
        assert(Device(serial: "192.168.0.23:5555", state: "device", model: "x").tcpMode)
        assert(!Device(serial: "adb-R3CX-abc._adb-tls-connect._tcp", state: "device", model: "x").tcpMode)
        let photo = RemoteFile(path: "/a.jpg", name: "a.jpg", size: 1, mtime: Date(timeIntervalSince1970: 1), isDir: false)
        let replaced = RemoteFile(path: "/a.jpg", name: "a.jpg", size: 1, mtime: Date(timeIntervalSince1970: 2), isDir: false)
        assert(ThumbnailStore.key(photo) != ThumbnailStore.key(replaced)) // a replaced photo gets a new thumbnail
        assert(ADB.phoneSerial(tlsName: "adb-R3KYC03SHRV-b3nHR7._adb-tls-connect._tcp") == "R3KYC03SHRV")
        assert(ADB.phoneSerial(tlsName: "192.168.0.23:5555") == nil)
        let tr = ADB.parseTrash("1795936228_0x01234|2048|regular file|/storage/emulated/0/DCIM/Camera/a|b.jpg\nbad\n")
        assert(tr.count == 1 && tr[0].name == "a|b.jpg" && tr[0].folder == "/storage/emulated/0/DCIM/Camera" && tr[0].size == 2048)
        do { // the old LimoDrop trash moves into the new one, keeping what's already there
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("narudrop-migration-test")
            try? FileManager.default.removeItem(at: root)
            let old = root.appendingPathComponent("old 휴지통"), new = root.appendingPathComponent("new 휴지통")
            for d in [old.appendingPathComponent("1_a"), new.appendingPathComponent("2_b")] {
                try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            }
            _ = FileManager.default.createFile(atPath: old.appendingPathComponent(".nomedia").path, contents: nil)
            let move = Migration.trashCommand(from: old.path, to: new.path)
            func sh(_ c: String) -> String { String(decoding: ADB.spawn("/bin/sh", ["-c", c], mergeStderr: true).out, as: UTF8.self) }
            assert(sh(move).contains("MOVED"))
            assert((try! FileManager.default.contentsOfDirectory(atPath: new.path)).sorted() == [".nomedia", "1_a", "2_b"])
            assert(!FileManager.default.fileExists(atPath: old.path))
            assert(!sh(move).contains("MOVED")) // nothing left to do
            try? FileManager.default.removeItem(at: root)
        }
        assert(tr[0].path == ADB.trashDir + "/1795936228_0x01234/a|b.jpg")
        let sums = ADB.parseMD5("764efa883dda1e11db47671c4a3bbd9e  md5test.txt\nmd5sum: x: No such file\n")
        assert(sums == ["md5test.txt": "764efa883dda1e11db47671c4a3bbd9e"])
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("narudrop-md5-test")
        try? Data("hi\n".utf8).write(to: tmp)
        assert(BackupCheck.md5(of: tmp) == "764efa883dda1e11db47671c4a3bbd9e") // same as the phone's md5sum
        // Backup check: matched by content whatever the name or folder; a same name with other bytes "differs".
        let mac = FileManager.default.temporaryDirectory.appendingPathComponent("narudrop-backup-test")
        try? FileManager.default.removeItem(at: mac)
        try? FileManager.default.createDirectory(at: mac.appendingPathComponent("2024/여행"), withIntermediateDirectories: true)
        try? Data("hi\n".utf8).write(to: mac.appendingPathComponent("2024/여행/renamed.jpg"))
        try? Data("yo\n".utf8).write(to: mac.appendingPathComponent("야구.jpg".decomposedStringWithCanonicalMapping)) // NFD, as Finder may store it
        let phone = [RemoteFile(path: "/p/IMG_1.jpg", name: "IMG_1.jpg", size: 3, mtime: .now, isDir: false),
                     RemoteFile(path: "/p/야구.jpg", name: "야구.jpg", size: 3, mtime: .now, isDir: false),
                     RemoteFile(path: "/p/gone.jpg", name: "gone.jpg", size: 99, mtime: .now, isDir: false)]
        let phoneSums = ["/p/IMG_1.jpg": "764efa883dda1e11db47671c4a3bbd9e", "/p/야구.jpg": "00000000000000000000000000000000"]
        let cacheFile = mac.appendingPathComponent(".cache/md5.json")
        let bc = BackupCheck.compare(phone, in: mac, cacheFile: cacheFile) { paths in phoneSums.filter { paths.contains($0.key) } }
        assert(bc.backedUp.map(\.name) == ["IMG_1.jpg"] && bc.differs.map(\.name) == ["야구.jpg"] && bc.missing.map(\.name) == ["gone.jpg"])
        let cached = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: cacheFile))) ?? [:]
        assert(cached.values.contains("764efa883dda1e11db47671c4a3bbd9e")) // the second check won't read the file again
        let stopped = BackupCheck.Stop()
        stopped.on = true
        assert(BackupCheck.compare(phone, in: mac, cacheFile: cacheFile, stop: stopped) { _ in phoneSums }.backedUp.isEmpty)
        try? FileManager.default.removeItem(at: mac)
        assert(QRPairing().payload.hasPrefix("WIFI:T:ADB;S:narudrop-") && QRPairing().image != nil)

        let day: TimeInterval = 86_400, t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let fs = [RemoteFile(path: "/b.mp4", name: "b.mp4", size: 30, mtime: t0, isDir: false),
                  RemoteFile(path: "/a.jpg", name: "a.jpg", size: 10, mtime: t0 + 2 * day, isDir: false),
                  RemoteFile(path: "/z", name: "z", size: 0, mtime: t0 + day, isDir: true),
                  RemoteFile(path: "/c.jpg", name: "c.jpg", size: 20, mtime: t0 + 2 * day + 60, isDir: false)]
        func names(_ s: [FileSection]) -> [String] { s.flatMap(\.files).map(\.name) }
        assert(names(FileSection.arrange(fs, sort: .name, ascending: true, group: .none)) == ["z", "a.jpg", "b.mp4", "c.jpg"])
        assert(names(FileSection.arrange(fs, sort: .size, ascending: false, group: .none)) == ["z", "b.mp4", "c.jpg", "a.jpg"])
        assert(names(FileSection.arrange(fs, sort: .date, ascending: false, group: .none)) == ["z", "c.jpg", "a.jpg", "b.mp4"])
        let byKind = FileSection.arrange(fs, sort: .name, ascending: true, group: .kind)
        assert(byKind.map(\.files.count) == [1, 2, 1] && names(byKind) == ["z", "a.jpg", "c.jpg", "b.mp4"])
        let byDay = FileSection.arrange(fs, sort: .name, ascending: true, group: .date)
        assert(byDay.count == 3 && byDay[0].files.map(\.name) == ["a.jpg", "c.jpg"] && byDay[2].files.map(\.name) == ["b.mp4"])
        assert(ADB.spawn("/bin/echo", ["야구"], mergeStderr: true) == (Data("야구\n".utf8), 0)) // stays NFC
        assert(ADB.spawn("/bin/sh", ["-c", "echo err >&2; exit 3"], mergeStderr: false) == (Data(), 3))

        let png = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1000, pixelsHigh: 500, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            .representation(using: .png, properties: [:])!
        let t = ThumbnailStore.downsample(png, maxPixel: 256)!
        assert(t.width == 256 && t.height == 128)
        assert(ThumbnailStore.downsample(Data("not an image".utf8), maxPixel: 256) == nil)

        // A smallest-possible HWP container: header, FAT in sector 0, directory in sector 1, PrvImage in sectors 2-9.
        var cfb = [UInt8](repeating: 0, count: 512 * 11)
        func put(_ o: Int, _ v: UInt32) { for i in 0..<4 { cfb[o + i] = UInt8(v >> (8 * UInt32(i)) & 0xFF) } }
        cfb.replaceSubrange(0..<8, with: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1])
        cfb[0x1E] = 9; cfb[0x20] = 6; put(0x2C, 1); put(0x30, 1); put(0x38, 4096); put(0x3C, 0xFFFF_FFFE); put(0x44, 0xFFFF_FFFE)
        for i in 0..<109 { put(0x4C + i * 4, i == 0 ? 0 : 0xFFFF_FFFF) }
        let fat: [UInt32] = [0xFFFF_FFFD, 0xFFFF_FFFE, 3, 4, 5, 6, 7, 8, 9, 0xFFFF_FFFE]
        for i in 0..<128 { put(512 + i * 4, i < fat.count ? fat[i] : 0xFFFF_FFFF) }
        func dirEntry(_ i: Int, _ name: String, type: UInt8, start: UInt32, size: UInt32) {
            let o = 1024 + i * 128, u = Array(name.utf16)
            for (j, c) in u.enumerated() { cfb[o + j * 2] = UInt8(c & 0xFF); cfb[o + j * 2 + 1] = UInt8(c >> 8) }
            cfb[o + 0x40] = UInt8((u.count + 1) * 2); cfb[o + 0x42] = type
            put(o + 0x74, start); put(o + 0x78, size)
        }
        dirEntry(0, "Root Entry", type: 5, start: 0xFFFF_FFFE, size: 0)
        dirEntry(1, "PrvImage", type: 2, start: 2, size: 4096)
        let pic = (0..<4096).map { UInt8($0 % 251) }
        cfb.replaceSubrange(1536..<1536 + 4096, with: pic)
        assert(HWP.preview(Data(cfb)) == Data(pic))
        assert(HWP.preview(Data("PK not an hwp".utf8)) == nil && HWP.preview(Data(cfb.prefix(600))) == nil)
        print("selftest OK")
    }
}
