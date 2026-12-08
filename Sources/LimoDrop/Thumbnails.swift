import AppKit
import CryptoKit
import ImageIO
import QuickLookThumbnailing

/// Loads thumbnails automatically as rows/tiles appear — no Space/Quick Look needed.
/// Order: disk cache -> MediaStore thumbnail (`content read`) -> full image via `cat` + ImageIO downsample.
@MainActor
final class ThumbnailStore: ObservableObject {
    @Published private(set) var images: [String: NSImage] = [:]
    /// Bumped on every reset, so tiles already on screen ask again (a refresh cancels their pending loads).
    @Published private(set) var generation = 0
    private var requested = Set<String>()
    private var serial = ""
    private var indexOp: Operation?
    private final class Index: @unchecked Sendable { var map: [String: String] = [:] }
    private var index = Index()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 4
        return q
    }()
    nonisolated static let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("LimoDrop/thumbs")

    func reset(serial: String, dir: String) {
        queue.cancelAllOperations()
        requested.removeAll()
        generation += 1
        if images.count > 500 { images.removeAll() } // bound memory
        self.serial = serial
        let index = Index()
        self.index = index
        let op = BlockOperation { index.map = ADB.mediaIndex(serial, dir) }
        indexOp = op
        queue.addOperation(op)
    }

    /// Path plus size and date: a file replaced under the same name gets a fresh thumbnail.
    nonisolated static func key(_ f: RemoteFile) -> String { "\(f.path)|\(f.size)|\(f.mtime.timeIntervalSince1970)" }

    func request(_ f: RemoteFile) {
        let key = Self.key(f)
        guard f.kind == .image || f.kind == .video || Self.docExts.contains(f.ext), images[key] == nil,
              let indexOp, requested.insert(key).inserted else { return }
        let serial = serial, index = index
        let hash = Insecure.MD5.hash(data: Data("\(serial)|\(key)".utf8)).map { String(format: "%02x", $0) }.joined()
        let cacheURL = Self.cacheDir.appendingPathComponent(hash + ".jpg")
        let op = BlockOperation { [weak self] in
            guard let img = Self.load(f, serial: serial, uri: index.map[f.path], cacheURL: cacheURL) else { return }
            DispatchQueue.main.async { self?.images[key] = img }
        }
        op.addDependency(indexOp)
        queue.addOperation(op)
    }

    /// Documents get a picture of their first page: Quick Look draws PDF and Office files, HWP/HWPX carry their own.
    nonisolated static let docExts: Set<String> = ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "hwp", "hwpx"]

    nonisolated static func load(_ f: RemoteFile, serial: String, uri: String?, cacheURL: URL) -> NSImage? {
        if let img = NSImage(contentsOf: cacheURL) { return img }
        var cg: CGImage?
        if docExts.contains(f.ext) {
            // The whole file has to come over to draw it; past 20 MB the icon is the better deal.
            if f.size < 20_000_000 {
                let r = ADB.run(["-s", serial, "exec-out", "cat \(shq(f.path))"], mergeStderr: false)
                if r.code == 0 { cg = documentThumbnail(r.out, ext: f.ext) }
            }
        } else {
            // Measured on a Galaxy S25 over USB: `cat` of a 3MB photo 0.19s, `content read` ~1s (JVM startup).
            // So photos read the file first; videos must use the MediaStore thumbnail.
            var sources: [String] = []
            if f.kind == .image, f.size < 40_000_000 { sources.append("cat \(shq(f.path))") }
            if let uri { sources.append("content read --uri \(uri)") }
            for cmd in sources {
                let r = ADB.run(["-s", serial, "exec-out", cmd], mergeStderr: false)
                if r.code == 0, let img = downsample(r.out, maxPixel: 256) { cg = img; break }
            }
        }
        guard let cg else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        if let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) {
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            try? jpg.write(to: cacheURL)
        }
        return NSImage(cgImage: cg, size: .zero)
    }

    nonisolated static func documentThumbnail(_ data: Data, ext: String) -> CGImage? {
        if ext == "hwp" { return HWP.preview(data).flatMap { downsample($0, maxPixel: 256) } }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
        guard (try? data.write(to: tmp)) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: tmp) }
        if ext == "hwpx" { // a zip with the first page saved as Preview/PrvImage.png
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            p.arguments = ["-p", tmp.path, "Preview/PrvImage.png"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return nil }
            let png = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return downsample(png, maxPixel: 256)
        }
        // .thumbnail only: no generic file icon when Quick Look can't draw the file.
        let req = QLThumbnailGenerator.Request(fileAt: tmp, size: CGSize(width: 128, height: 128), scale: 2, representationTypes: .thumbnail)
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var out: CGImage?
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in out = rep?.cgImage; done.signal() }
        _ = done.wait(timeout: .now() + 10)
        return out
    }

    nonisolated static func downsample(_ data: Data, maxPixel: Int) -> CGImage? {
        guard !data.isEmpty, let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}

/// Hancom HWP 5.0 files are OLE compound files; the first page is kept as a picture in the "PrvImage" stream.
enum HWP {
    static func preview(_ d: Data) -> Data? {
        let b = [UInt8](d)
        guard b.count >= 512, b.starts(with: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]) else { return nil }
        func u16(_ o: Int) -> Int { o + 2 <= b.count ? Int(b[o]) | Int(b[o + 1]) << 8 : 0 }
        func u32(_ o: Int) -> UInt32 { o + 4 <= b.count ? UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24 : 0xFFFF_FFFE }
        let shift = u16(0x1E)
        guard (9...12).contains(shift) else { return nil }
        let ss = 1 << shift, maxSectors = b.count / ss + 1
        let end: UInt32 = 0xFFFF_FFFA // this and above: free, end of chain, FAT markers
        func sector(_ n: UInt32) -> ArraySlice<UInt8> {
            let o = (Int(n) + 1) * ss
            return o < b.count ? b[o..<min(o + ss, b.count)] : []
        }
        // FAT sectors are listed in the header (109) and then in a chain of DIFAT sectors.
        var fatSectors = (0..<109).map { u32(0x4C + $0 * 4) }
        var difat = u32(0x44)
        var hops = 0
        while difat < end, hops < maxSectors {
            let o = (Int(difat) + 1) * ss
            fatSectors += (0..<(ss / 4 - 1)).map { u32(o + $0 * 4) }
            difat = u32(o + ss - 4)
            hops += 1
        }
        var fat: [UInt32] = []
        for n in fatSectors.prefix(Int(u32(0x2C))) where n < end {
            let o = (Int(n) + 1) * ss
            fat += (0..<(ss / 4)).map { u32(o + $0 * 4) }
        }
        func chain(_ start: UInt32, _ table: [UInt32]) -> [UInt32] {
            var out: [UInt32] = [], n = start
            while n < end, Int(n) < table.count, out.count < maxSectors { out.append(n); n = table[Int(n)] }
            return out
        }
        func read(_ start: UInt32) -> [UInt8] { chain(start, fat).flatMap { sector($0) } }
        let dir = read(u32(0x30))
        guard dir.count >= 128 else { return nil }
        func entry(_ i: Int) -> (name: String, start: UInt32, size: Int) {
            let e = Array(dir[i * 128..<(i + 1) * 128])
            let len = max(0, min(64, Int(e[0x40]) | Int(e[0x41]) << 8) - 2)
            let name = String(decoding: stride(from: 0, to: len, by: 2).map { UInt16(e[$0]) | UInt16(e[$0 + 1]) << 8 }, as: UTF16.self)
            let start = UInt32(e[0x74]) | UInt32(e[0x75]) << 8 | UInt32(e[0x76]) << 16 | UInt32(e[0x77]) << 24
            let size = Int(e[0x78]) | Int(e[0x79]) << 8 | Int(e[0x7A]) << 16 | Int(e[0x7B]) << 24
            return (name, start, size)
        }
        guard let i = (0..<dir.count / 128).first(where: { entry($0).name == "PrvImage" }) else { return nil }
        let img = entry(i)
        guard img.size > 0, img.size < 20_000_000 else { return nil }
        if img.size >= Int(u32(0x38)) { // big streams live in ordinary sectors
            return Data(read(img.start).prefix(img.size))
        }
        // Small ones live in 64-byte pieces of the mini stream, which is the root entry's data.
        let mini = read(entry(0).start)
        var miniFAT: [UInt32] = []
        for n in chain(u32(0x3C), fat) {
            let o = (Int(n) + 1) * ss
            miniFAT += (0..<(ss / 4)).map { u32(o + $0 * 4) }
        }
        let ms = 1 << u16(0x20)
        let bytes = chain(img.start, miniFAT).flatMap { n -> ArraySlice<UInt8> in
            let o = Int(n) * ms
            return o < mini.count ? mini[o..<min(o + ms, mini.count)] : []
        }
        return Data(bytes.prefix(img.size))
    }
}
