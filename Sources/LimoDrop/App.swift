import AppKit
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
    @Published var files: [RemoteFile] = []
    @Published var selection = Set<String>()
    @Published var loading = false
    @Published var busy: String?
    @Published var error: String?
    @Published var grid = true
    @Published var previewURL: URL?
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
        guard let serial, !selection.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = String(localized: "Download Here")
        guard panel.runModal() == .OK, let to = panel.url else { return }
        let items = selectedFiles
        run("Downloading \(items.count) item(s)…") {
            for f in items { if let err = ADB.pull(serial, f.path, toDir: to.path) { return err } }
            return nil
        } then: { NSWorkspace.shared.activateFileViewerSelecting(items.map { to.appendingPathComponent($0.name) }) }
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
                        Button { if d.ready { model.serial = d.serial } } label: {
                            Label(d.ready ? d.model : "\(d.model) (\(d.state))", systemImage: "iphone")
                        }
                        .buttonStyle(.plain)
                        .fontWeight(d.serial == model.serial ? .semibold : .regular)
                    }
                }
                Section("Places") {
                    ForEach(places, id: \.0) { p in
                        Button { model.open(deviceRoot + p.2) } label: { Label(LocalizedStringKey(p.0), systemImage: p.1) }.buttonStyle(.plain)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200)
        } detail: {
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
            .overlay(alignment: .bottom) {
                if let b = model.busy {
                    HStack { ProgressView().controlSize(.small); Text(b) }.padding(8).background(.regularMaterial, in: Capsule()).padding()
                }
            }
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
                    Button { askFolder = true } label: { Image(systemName: "folder.badge.plus") }.help("New Folder")
                    Button { model.chooseUpload() } label: { Image(systemName: "square.and.arrow.up") }.help("Upload to phone")
                    Button { model.download() } label: { Image(systemName: "square.and.arrow.down") }.help("Download to Mac")
                        .disabled(model.selection.isEmpty)
                    Button { confirmDelete = true } label: { Image(systemName: "trash") }.help("Delete")
                        .disabled(model.selection.isEmpty)
                    Button { model.load() } label: { Image(systemName: "arrow.clockwise") }.help("Refresh")
                }
            }
        }
        .task { await model.pollDevices() }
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
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 12)], spacing: 12) {
                ForEach(model.files) { f in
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
                }
            }
            .padding()
            .dragsSelection(model)
        }
        .id(model.path) // new folder starts at the top
        .focusable()
        .focusEffectDisabled()
    }
}

/// Plain rows instead of Table: Table's own row dragging never delivers files to Finder.
struct ListBrowser: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(model.files) { f in
                    let sel = model.selection.contains(f.id)
                    HStack {
                        ThumbView(file: f, size: 32, store: model.thumbs)
                        Text(f.name).lineLimit(1)
                        Spacer()
                        Text(f.isDir ? "—" : ByteCountFormatter.string(fromByteCount: f.size, countStyle: .file))
                            .frame(width: 90, alignment: .trailing)
                        Text(f.mtime, format: .dateTime.year().month().day().hour().minute())
                            .frame(width: 170, alignment: .trailing)
                    }
                    .foregroundStyle(sel ? .white : .primary)
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .background(sel ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 5))
                    .fileItem(f, model: model)
                }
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
                model.files.filter { ids.contains($0.id) }.map { DragFile(file: $0, serial: serial) }
            }
            .dragContainerSelection(model.files.map(\.id).filter { model.selection.contains($0) })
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
        assert(ADB.spawn("/bin/echo", ["야구"], mergeStderr: true) == (Data("야구\n".utf8), 0)) // stays NFC
        assert(ADB.spawn("/bin/sh", ["-c", "echo err >&2; exit 3"], mergeStderr: false) == (Data(), 3))
        assert(ADB.parseServerPorts("adb -L tcp:56037 fork-server server --reply-fd 4\n/x/adb -P 5037 track-devices -l\nvim adb.txt\n") == ["56037"])

        let png = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1000, pixelsHigh: 500, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            .representation(using: .png, properties: [:])!
        let t = ThumbnailStore.downsample(png, maxPixel: 256)!
        assert(t.width == 256 && t.height == 128)
        assert(ThumbnailStore.downsample(Data("not an image".utf8), maxPixel: 256) == nil)
        print("selftest OK")
    }
}
