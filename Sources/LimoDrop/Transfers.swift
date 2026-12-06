import Foundation

/// Bytes moving between the phone and the Mac, for the progress bar and the time-left estimate.
/// ADB.pull and ADB.push report each file; a caller that knows a batch's size announces it first so the bar doesn't jump.
final class Transfers: @unchecked Sendable {
    static let shared = Transfers()

    struct Snapshot: Equatable {
        var done: Int64, total: Int64, started: Date
        var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
        var speed: Double { done > 0 ? Double(done) / max(0.5, Date().timeIntervalSince(started)) : 0 } // bytes per second
        /// Seconds left at the average speed so far; nil until there's enough to go on.
        var remaining: TimeInterval? {
            guard Date().timeIntervalSince(started) > 2, speed > 0, total > done else { return nil }
            return Double(total - done) / speed
        }
    }

    private let lock = NSLock()
    private var batches = 0, expected: Int64 = 0, finished: Int64 = 0, started: Date?
    private var active: [UUID: (size: Int64, measure: () -> Int64)] = [:]
    private var latest: Snapshot?
    private var pids = Set<pid_t>(), stopped = false

    /// What a pull or push returns when the user stopped it; shown as nothing, not as an error.
    static let cancelMessage = String(localized: "Transfer stopped.")

    /// True from Stop until the next transfer starts; copies check it before and after each file.
    var cancelled: Bool { lock.withLock { stopped } }

    /// Stops what's copying now and everything queued behind it in the same run.
    func cancel() {
        let running = lock.withLock { stopped = started != nil; return pids }
        running.forEach { kill($0, SIGKILL) } // adb ignores SIGTERM mid-copy (seen on a real pull)
    }

    /// The adb processes doing the copying, so Stop can end them.
    func track(_ pid: pid_t) { lock.withLock { _ = pids.insert(pid) } }
    func untrack(_ pid: pid_t) { lock.withLock { _ = pids.remove(pid) } }

    /// The latest measurement, refreshed twice a second while anything moves; nil when idle.
    var last: Snapshot? { lock.withLock { latest } }

    /// Runs a batch of copies that add up to `bytes`.
    func batch<T>(_ bytes: Int64, _ work: () -> T) -> T {
        lock.withLock { begin(); batches += 1; expected += bytes }
        defer { lock.withLock { batches -= 1; endIfIdle() } }
        return work()
    }

    /// Runs one copy of `size` bytes; `measure` says how much of it has arrived so far.
    func file<T>(_ size: Int64, measure: @escaping () -> Int64, _ work: () -> T) -> T {
        let id = UUID()
        lock.withLock { begin(); active[id] = (size, measure) }
        defer { lock.withLock { active[id] = nil; finished += size; endIfIdle() } }
        return work()
    }

    private func begin() { // under the lock
        guard started == nil else { return }
        stopped = false
        let start = Date()
        started = start
        latest = Snapshot(done: 0, total: 0, started: start)
        Thread.detachNewThread { [self] in poll(start) }
    }

    private func endIfIdle() { // under the lock
        guard batches == 0, active.isEmpty else { return }
        (started, expected, finished, latest) = (nil, 0, 0, nil)
    }

    private func poll(_ start: Date) {
        while true {
            let (files, base, exp, now) = lock.withLock { (Array(active.values), finished, expected, started) }
            guard now == start else { return } // that run ended; a newer one has its own poller
            let partial = files.reduce(Int64(0)) { $0 + min($1.size, max(0, $1.measure())) } // measured outside the lock: may call adb
            lock.withLock {
                guard started == start else { return }
                let total = max(exp, base + files.reduce(0) { $0 + $1.size })
                latest = Snapshot(done: min(total, base + partial), total: total, started: start)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    /// Bytes in a file, or in everything under a folder.
    static func localSize(_ url: URL) -> Int64 {
        var url = url
        url.removeAllCachedResourceValues() // URL caches sizes, so a growing file would look stuck
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey]
        guard let v = try? url.resourceValues(forKeys: keys) else { return 0 }
        guard v.isDirectory == true else { return Int64(v.fileSize ?? 0) }
        var sum: Int64 = 0
        let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys))
        while let u = walker?.nextObject() as? URL { sum += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return sum
    }
}
