import AppKit
import CryptoKit
import ImageIO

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
        guard f.kind == .image || f.kind == .video, images[key] == nil,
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

    nonisolated static func load(_ f: RemoteFile, serial: String, uri: String?, cacheURL: URL) -> NSImage? {
        if let img = NSImage(contentsOf: cacheURL) { return img }
        // Measured on a Galaxy S25 over USB: `cat` of a 3MB photo 0.19s, `content read` ~1s (JVM startup).
        // So photos read the file first; videos must use the MediaStore thumbnail.
        var sources: [String] = []
        if f.kind == .image, f.size < 40_000_000 { sources.append("cat \(shq(f.path))") }
        if let uri { sources.append("content read --uri \(uri)") }
        for cmd in sources {
            let r = ADB.run(["-s", serial, "exec-out", cmd], mergeStderr: false)
            guard r.code == 0, let cg = downsample(r.out, maxPixel: 256) else { continue }
            let rep = NSBitmapImageRep(cgImage: cg)
            if let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) {
                try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
                try? jpg.write(to: cacheURL)
            }
            return NSImage(cgImage: cg, size: .zero)
        }
        return nil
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
