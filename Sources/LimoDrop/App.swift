import AppKit
import CoreImage.CIFilterBuiltins
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--selftest") { SelfTest.run(); return }
        LimoDropApp.main()
    }
}

struct LimoDropApp: App {
    @StateObject private var model = AppModel()
    var body: some Scene {
        WindowGroup("LimoDrop") { ContentView().environmentObject(model).frame(minWidth: 800, minHeight: 500) }
    }
}

func bg<T>(_ work: @escaping () -> T) async -> T {
    await withCheckedContinuation { c in DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: work()) } }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var devices: [Device] = []
    @Published var serial: String? { didSet { if serial != oldValue { history = []; path = deviceRoot; load() } } }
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
    @Published var loading = false
    @Published var busy: String?
    @Published var error: String?
    @Published var grid = true
    @Published var previewURL: URL?
    @Published var showWireless = false
    // Mac panel: nil hides it.
    @Published var macDir: URL?
    @Published var macFiles: [URL] = []
    @Published var macSelection = Set<URL>()
    @Published var volumes: [URL] = []
    let thumbs = ThumbnailStore()
    private var history: [String] = []

    var selectedFiles: [RemoteFile] { files.filter { selection.contains($0.id) } }

    func pollDevices() async {
        while !Task.isCancelled {
            let d = await bg { ADB.devices() }
            if d != devices { devices = d }
            if serial.map({ s in !d.contains { $0.serial == s && $0.ready } }) ?? true {
                serial = d.first(where: \.ready)?.serial
            }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    private func arrange() {
        sections = FileSection.arrange(files, sort: sort, ascending: ascending, group: group)
        shown = sections.flatMap(\.files)
    }

    func open(_ p: String) { history.append(path); path = p; load() }
    func back() { if let p = history.popLast() { path = p; load() } }
    func up() { if path != "/" { open((path as NSString).deletingLastPathComponent) } }
    var canGoBack: Bool { !history.isEmpty }

    func load() {
        selection = []
        guard let serial else { files = []; return }
        let dir = path
        thumbs.reset(serial: serial, dir: dir)
        loading = true
        Task {
            let (f, err) = await bg { ADB.list(serial, dir) }
            guard dir == path else { return } // user navigated away meanwhile
            files = f
            error = err
            loading = false
        }
    }

    func activate(_ f: RemoteFile) { f.isDir ? open(f.path) : preview(f) }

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
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LimoDrop-drag/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let err = ADB.pull(serial, f.path, toDir: dir.path) {
            throw NSError(domain: "LimoDrop", code: 1, userInfo: [NSLocalizedDescriptionKey: err])
        }
        return dir.appendingPathComponent(f.name)
    }

    /// Quick Look the full file (still available via Space / double-click).
    func preview(_ f: RemoteFile) {
        guard let serial, !f.isDir else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LimoDrop-preview")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(f.name)
        run("Loading preview…") { ADB.pull(serial, f.path, toDir: dir.path) } then: { self.previewURL = dest }
    }

    func download() {
        guard !selection.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = String(localized: "Download Here")
        guard panel.runModal() == .OK, let to = panel.url else { return }
        download(to: to) { NSWorkspace.shared.activateFileViewerSelecting($0) }
    }

    /// Pulls the selected phone files into a Mac folder (or a drive), then hands over the new URLs.
    func download(to dir: URL, then done: @escaping ([URL]) -> Void) {
        guard let serial, !selection.isEmpty else { return }
        let items = selectedFiles
        run("Downloading \(items.count) item(s)…") {
            for f in items { if let err = ADB.pull(serial, f.path, toDir: dir.path) { return err } }
            return nil
        } then: { done(items.map { dir.appendingPathComponent($0.name) }) }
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
        run("Ejecting…") {
            do { try NSWorkspace.shared.unmountAndEjectDevice(at: v); return nil } catch { return error.localizedDescription }
        } then: { self.loadVolumes() }
    }

    func copyToMac() {
        guard let dir = macDir else { return }
        download(to: dir) { urls in self.loadMac(); self.macSelection = Set(urls) }
    }

    /// Something dropped on the Mac panel: phone items arrive as file promises, Finder items as file URLs.
    func receiveOnMac(_ providers: [NSItemProvider]) {
        guard let dir = macDir else { return }
        busy = String(localized: "Copying \(providers.count) item(s) to the Mac…")
        Task {
            var failure: String?
            for p in providers {
                do { try await Self.save(p, into: dir) } catch { failure = error.localizedDescription }
            }
            busy = nil
            if let failure { error = failure }
            loadMac()
        }
    }

    nonisolated static func save(_ p: NSItemProvider, into dir: URL) async throws {
        if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            guard let data = try await p.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data,
                  let src = URL(dataRepresentation: data, relativeTo: nil),
                  src.deletingLastPathComponent().standardizedFileURL != dir.standardizedFileURL else { return }
            try FileManager.default.copyItem(at: src, to: dir.appendingPathComponent(src.lastPathComponent))
            return
        }
        let type = p.hasItemConformingToTypeIdentifier(UTType.folder.identifier) ? UTType.folder : .data
        let name = p.suggestedName
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            _ = p.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, err in
                guard let url else { return c.resume(throwing: err ?? CocoaError(.fileReadUnknown)) }
                // The pulled copy is deleted after this returns, so move it into place.
                do { try FileManager.default.moveItem(at: url, to: dir.appendingPathComponent(name ?? url.lastPathComponent)); c.resume() }
                catch { c.resume(throwing: error) }
            }
        }
    }

    func chooseUpload() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Upload")
        if panel.runModal() == .OK { upload(panel.urls) }
    }

    func upload(_ urls: [URL]) {
        guard let serial, !urls.isEmpty else { return }
        let dir = path
        run("Uploading \(urls.count) item(s)…") {
            for u in urls { if let err = ADB.push(serial, u, toDir: dir) { return err } }
            return nil
        } then: { self.load() }
    }

    func deleteSelected() {
        guard let serial else { return }
        let paths = selectedFiles.map(\.path)
        run("Deleting…") { ADB.remove(serial, paths) } then: { self.load() }
    }

    func mkdir(_ name: String) {
        guard let serial, !name.isEmpty, !name.contains("/") else { return }
        let p = path + "/" + name
        run("Creating folder…") { ADB.mkdir(serial, p) } then: { self.load() }
    }

    // Wireless debugging. The sheet closes itself once a wireless phone shows up.
    func switchToWireless(_ serial: String) { run("Switching to Wi-Fi…") { ADB.switchToWireless(serial) } then: {} }
    func pair(_ addr: String, _ code: String) { run("Pairing…") { ADB.pairAndConnect(addr, code) } then: {} }
    func connect(_ addr: String) { run("Connecting…") { ADB.connect(addr) } then: {} }
    func disconnect(_ serial: String) { Task { await bg { ADB.disconnect(serial) } } }

    /// Runs `work` off the main thread; it returns an error message or nil.
    private func run(_ label: String.LocalizationValue, _ work: @escaping () -> String?, then done: @escaping () -> Void) {
        busy = String(localized: label)
        Task {
            let err = await bg(work)
            busy = nil
            if let err { error = err } else { done() }
        }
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
    @State private var confirmDelete = false
    @State private var askFolder = false
    @State private var folderName = ""

    var body: some View {
        NavigationSplitView {
            List {
                Section("Device") {
                    if model.devices.isEmpty {
                        Text(ADB.path == nil ? LocalizedStringKey("adb not found") : "Connect a phone via USB\nand enable USB debugging").foregroundStyle(.secondary)
                    }
                    ForEach(model.devices) { d in
                        HStack {
                            Button { if d.ready { model.serial = d.serial } } label: {
                                Label(d.ready ? d.model : "\(d.model) (\(d.state))", systemImage: d.wireless ? "wifi" : "iphone")
                            }
                            .buttonStyle(.plain)
                            if d.wireless {
                                Spacer()
                                Button { model.disconnect(d.serial) } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain).foregroundStyle(.secondary)
                                    .help("Disconnect and turn off Wireless debugging on the phone")
                                    .accessibilityLabel("Disconnect")
                            }
                        }
                        .fontWeight(d.serial == model.serial ? .semibold : .regular)
                        .contextMenu { if d.wireless { Button("Disconnect") { model.disconnect(d.serial) } } }
                    }
                    Button { model.showWireless = true } label: { Label("Connect Wirelessly…", systemImage: "wifi.circle") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).disabled(ADB.path == nil)
                }
                Section("Places") {
                    ForEach(places, id: \.0) { p in
                        Button { model.open(deviceRoot + p.2) } label: { Label(LocalizedStringKey(p.0), systemImage: p.1) }.buttonStyle(.plain)
                    }
                }
                Section("Mac") {
                    ForEach(macPlaces, id: \.0) { p in
                        Button { model.openMac(p.2) } label: { Label(LocalizedStringKey(p.0), systemImage: p.1) }.buttonStyle(.plain)
                    }
                    ForEach(model.volumes, id: \.self) { v in
                        HStack {
                            Button { model.openMac(v) } label: {
                                Label((try? v.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName) ?? v.lastPathComponent,
                                      systemImage: "externaldrive.fill")
                            }
                            .buttonStyle(.plain)
                            Spacer()
                            Button { model.eject(v) } label: { Image(systemName: "eject.fill") }
                                .buttonStyle(.plain).foregroundStyle(.secondary).help("Eject").accessibilityLabel("Eject")
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200)
        } detail: {
            HSplitView {
            Group {
                if model.serial == nil {
                    ContentUnavailableView("No device", systemImage: "cable.connector", description: Text("Plug in an Android phone with USB debugging on."))
                } else if model.grid {
                    GridBrowser()
                } else {
                    ListBrowser()
                }
            }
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
            .frame(minWidth: 320, maxWidth: .infinity)
            if model.macDir != nil { MacPane().frame(minWidth: 280, idealWidth: 380, maxWidth: .infinity) }
            }
            .overlay(alignment: .bottom) {
                if let b = model.busy {
                    HStack { ProgressView().controlSize(.small); Text(b) }.padding(8).background(.regularMaterial, in: Capsule()).padding()
                }
            }
            .onKeyPress(.space) {
                guard let f = model.selectedFiles.first, !f.isDir else { return .ignored }
                model.preview(f)
                return .handled
            }
            .quickLookPreview($model.previewURL)
            .navigationTitle(model.path.replacingOccurrences(of: deviceRoot, with: String(localized: "Internal Storage")))
            .toolbar {
                ToolbarItemGroup(placement: .navigation) {
                    Button { model.back() } label: { Image(systemName: "chevron.left") }.disabled(!model.canGoBack)
                    Button { model.up() } label: { Image(systemName: "arrow.up") }
                }
                ToolbarItemGroup {
                    Picker("View", selection: $model.grid) {
                        Image(systemName: "square.grid.2x2").tag(true)
                        Image(systemName: "list.bullet").tag(false)
                    }.pickerStyle(.segmented)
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
                    } label: { Image(systemName: "arrow.up.arrow.down") }
                    .help("Sort and Group")
                    Button { askFolder = true } label: { Image(systemName: "folder.badge.plus") }.help("New Folder")
                    Button { model.chooseUpload() } label: { Image(systemName: "square.and.arrow.up") }.help("Upload to phone")
                    Button { model.download() } label: { Image(systemName: "square.and.arrow.down") }.help("Download to Mac")
                        .disabled(model.selection.isEmpty)
                    Button { confirmDelete = true } label: { Image(systemName: "trash") }.help("Delete")
                        .disabled(model.selection.isEmpty)
                    Button { model.load() } label: { Image(systemName: "arrow.clockwise") }.help("Refresh")
                    if model.macDir != nil {
                        Button { model.copyToMac() } label: { Image(systemName: "arrow.right.doc.on.clipboard") }.help("Copy to Mac Panel")
                            .disabled(model.selection.isEmpty)
                    }
                    Button { model.macDir == nil ? model.openMac(macPlaces[0].2) : (model.macDir = nil) } label: {
                        Image(systemName: "sidebar.right")
                    }.help(model.macDir == nil ? "Show Mac Panel" : "Hide Mac Panel")
                }
            }
        }
        .task { await model.pollDevices() }
        .onAppear { model.loadVolumes() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in model.loadVolumes() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in model.loadVolumes() }
        .sheet(isPresented: $model.showWireless) { WirelessSheet().environmentObject(model) }
        .confirmationDialog("Delete \(model.selection.count) item(s) from the phone? This can't be undone.",
                            isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { model.deleteSelected() }
        }
        .alert("New Folder", isPresented: $askFolder) {
            TextField("Name", text: $folderName)
            Button("Create") { model.mkdir(folderName); folderName = "" }
            Button("Cancel", role: .cancel) { folderName = "" }
        }
        .alert("Error", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") {}
        } message: { Text(model.error ?? "") }
    }
}

/// Pairing by QR code works like Android Studio's: the phone scans a Wi-Fi-style code, then advertises a
/// pairing service with that name over mDNS, and the Mac pairs with it using the code's password.
struct QRPairing {
    let name = "limodrop-" + QRPairing.random(6)
    let password = QRPairing.random(10)
    var payload: String { "WIFI:T:ADB;S:\(name);P:\(password);;" }
    static func random(_ n: Int) -> String { String((0..<n).map { _ in "abcdefghjkmnpqrstuvwxyz23456789".randomElement()! }) }

    var image: NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(payload.utf8)
        guard let ci = f.outputImage, let cg = CIContext().createCGImage(ci, from: ci.extent) else { return nil }
        return NSImage(cgImage: cg, size: ci.extent.size)
    }
}

struct WirelessSheet: View {
    enum Method: String, CaseIterable { case qr = "QR Code", code = "Pairing Code", usb = "USB Cable" }
    @EnvironmentObject var model: AppModel
    @State private var method = Method.qr
    @State private var qr = QRPairing()
    @State private var qrPairing = false
    @State private var pairAddr = ""
    @State private var code = ""
    @State private var connectAddr = ""

    var usbPhone: Device? { model.devices.first { $0.ready && !$0.wireless } }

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
                        Text("On the phone: Developer options → Wireless debugging → Pair device with QR code, then scan this code. The phone and the Mac must be on the same Wi-Fi.").foregroundStyle(.secondary)
                    }
                case .code:
                    Section {
                        TextField("IP address and port", text: $pairAddr, prompt: Text(verbatim: "192.168.0.10:41234"))
                        TextField("Pairing code", text: $code, prompt: Text(verbatim: "123456"))
                        Button("Pair") { model.pair(pairAddr, code) }
                            .disabled(pairAddr.isEmpty || code.isEmpty || model.busy != nil)
                    } footer: {
                        Text("On the phone: Developer options → Wireless debugging → Pair device with pairing code. The address fills in by itself when the Mac finds the phone.").foregroundStyle(.secondary)
                    }
                    Section {
                        TextField("IP address and port", text: $connectAddr, prompt: Text(verbatim: "192.168.0.10:37000"))
                        Button("Connect") { model.connect(connectAddr) }
                            .disabled(connectAddr.isEmpty || model.busy != nil)
                    } header: {
                        Text("Connect a paired phone")
                    } footer: {
                        Text("Use the IP address and port shown at the top of Wireless debugging.").foregroundStyle(.secondary)
                    }
                case .usb:
                    Section {
                        Button("Switch to Wi-Fi") { if let d = usbPhone { model.switchToWireless(d.serial) } }
                            .disabled(usbPhone == nil || model.busy != nil)
                    } header: {
                        Text("Phone connected by USB")
                    } footer: {
                        Text("Keep the phone and the Mac on the same Wi-Fi. You can unplug the cable afterwards.").foregroundStyle(.secondary)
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
        .alert("Error", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") {}
        } message: { Text(model.error ?? "") }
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
struct MacPane: View {
    @EnvironmentObject var model: AppModel
    @State private var targeted = false

    var body: some View {
        let dir = model.macDir ?? FileManager.default.homeDirectoryForCurrentUser
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { model.openMac(dir.deletingLastPathComponent()) } label: { Image(systemName: "arrow.up") }
                    .disabled(dir.path == "/").help("Up")
                Image(systemName: dir.path.hasPrefix("/Volumes/") ? "externaldrive.fill" : "laptopcomputer").foregroundStyle(.secondary)
                Text(FileManager.default.displayName(atPath: dir.path)).font(.headline).lineLimit(1)
                Spacer()
                Button { model.upload(Array(model.macSelection)) } label: { Label("Send to Phone", systemImage: "arrow.left.doc.on.clipboard") }
                    .disabled(model.macSelection.isEmpty || model.serial == nil)
                Button { model.loadMac() } label: { Image(systemName: "arrow.clockwise") }.help("Refresh")
            }
            .buttonStyle(.borderless)
            .padding(8)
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
                .contentShape(Rectangle())
                // The row's drag handler swallows List's own double-click, so catch it here too.
                .simultaneousGesture(TapGesture(count: 2).onEnded { model.openOnMac(u) })
                .onDrag { NSItemProvider(contentsOf: u) ?? NSItemProvider() }
            }
            .contextMenu(forSelectionType: URL.self) { urls in
                Button("Send to Phone") { model.upload(Array(urls)) }.disabled(model.serial == nil)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(Array(urls)) }
            } primaryAction: { urls in
                if let u = urls.first { model.openOnMac(u) }
            }
            .overlay { if targeted { RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 3).padding(2) } }
            .onDrop(of: [.fileURL, .folder, .data], isTargeted: $targeted) { model.receiveOnMac($0); return true }
        }
    }
}

struct ThumbView: View {
    let file: RemoteFile
    let size: CGFloat
    @ObservedObject var store: ThumbnailStore

    var body: some View {
        Group {
            if let img = store.images[file.path] {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: size > 40 ? 6 : 3))
                    .overlay {
                        if file.kind == .video {
                            Image(systemName: "play.circle.fill").font(.system(size: size * 0.3)).foregroundStyle(.white).shadow(radius: 2)
                        }
                    }
            } else {
                Image(systemName: file.icon).resizable().aspectRatio(contentMode: .fit)
                    .padding(size * 0.18).foregroundStyle(file.isDir ? Color.accentColor : .secondary)
            }
        }
        .frame(width: size, height: size)
        .onAppear { store.request(file) }
    }
}

struct GridBrowser: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 12)], spacing: 12, pinnedViews: .sectionHeaders) {
                ForEach(model.sections) { s in Section { ForEach(s.files) { f in
                    let sel = model.selection.contains(f.id)
                    VStack(spacing: 4) {
                        ThumbView(file: f, size: 100, store: model.thumbs)
                        Text(f.name).font(.caption).lineLimit(2).multilineTextAlignment(.center)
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
        .id(model.path) // new folder starts at the top
        .focusable()
        .focusEffectDisabled()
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
        .id(model.path)
        .focusable()
        .focusEffectDisabled()
    }
}

extension View {
    /// Click selects, ⌘-click toggles, double-click opens, right-click menu, drag out to Finder.
    func fileItem(_ f: RemoteFile, model: AppModel) -> some View {
        contentShape(Rectangle())
            .onTapGesture { model.selection = [f.id] }
            // SwiftUI matches ⌘ on the click itself (reading NSEvent flags later misses it).
            .highPriorityGesture(TapGesture().modifiers(.command).onEnded {
                if model.selection.contains(f.id) { model.selection.remove(f.id) } else { model.selection.insert(f.id) }
            })
            .simultaneousGesture(TapGesture(count: 2).onEnded { model.activate(f) })
            .contextMenu { FileMenu(file: f) }
            .dragSource(f, model: model)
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
        Button("Download…") {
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
        assert(QRPairing().payload.hasPrefix("WIFI:T:ADB;S:limodrop-") && QRPairing().image != nil)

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
        print("selftest OK")
    }
}
