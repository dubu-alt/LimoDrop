import AppKit
import NaruDropLiveShared
#if canImport(ActivityKit)
import ActivityKit
#endif

/// Real-time alerts: files moving, a transfer finished, new photos on the phone, a backup check done, a phone gone.
/// On macOS 27.3 and later they're a Live Activity in the menu bar that updates as things happen.
/// Before 27.3 (or with Live Activities off in System Settings) the finished events come as ordinary notifications.
@MainActor
final class LiveStatus: ObservableObject {
    static let shared = LiveStatus()

    weak var model: AppModel?
    /// Posts an ordinary notification (set by the app delegate).
    var notify: (_ title: String, _ body: String) -> Void = { _, _ in }

    /// Live Activities exist from macOS 27.3. `NARUDROP_LEGACY_ALERTS=1` takes the older path on any macOS, for testing.
    static var liveSupported: Bool {
        if ProcessInfo.processInfo.environment["NARUDROP_LEGACY_ALERTS"] == "1" { return false }
        if #available(macOS 27.3, *) { return true }
        return false
    }

    private var timer: Timer?
    private var enabled: Bool { model?.liveAlerts ?? true }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in MainActor.assumeIsolated { LiveStatus.shared.tick() } }
        if Self.liveSupported, #available(macOS 27.3, *) { serial { await Self.endLeftovers() } }
    }

    /// Clears the menu bar on quit, so no activity is left behind showing an old state.
    func stop() {
        guard Self.liveSupported, #available(macOS 27.3, *) else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached { await Self.endLeftovers(); done.signal() }
        _ = done.wait(timeout: .now() + 1)
    }

    // MARK: Transfers

    private var moving = false, label = "", started = Date(), lastSnap: Transfers.Snapshot?
    private var endedAt = Date.distantPast, pendingDone: Task<Void, Never>?

    private func tick() {
        if let s = Transfers.shared.last {
            if !moving { moving = true; started = s.started; label = ""; pendingDone?.cancel() }
            if let b = model?.busy, !b.isEmpty { label = b.replacingOccurrences(of: "…", with: "") }
            lastSnap = s
            guard s.total > 0 else { return }
            show(LiveState(kind: .transferring, title: label.isEmpty ? String(localized: "Transferring") : label,
                           detail: s.summary, short: "\(Int(s.fraction * 100))%", progress: s.fraction))
        } else if moving {
            moving = false
            endedAt = Date()
            let (stopped, snap, took) = (Transfers.shared.cancelled, lastSnap, Date().timeIntervalSince(started))
            // A failure is reported by the caller a moment after the copy ends: wait for it rather than say "done" first.
            pendingDone = Task {
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                self.transferEnded(stopped: stopped, snap: snap, took: took)
            }
        }
    }

    private func transferEnded(stopped: Bool, snap: Transfers.Snapshot?, took: TimeInterval) {
        let size = snap.map { ByteCountFormatter.string(fromByteCount: stopped ? $0.done : $0.total, countStyle: .file) } ?? ""
        let time = Duration.seconds(max(1, took.rounded())).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
        if stopped {
            event(LiveState(kind: .stopped, title: String(localized: "Transfer Stopped"),
                            detail: String(localized: "\(size) copied. Finished files were kept.")), quietInWindow: true)
        } else {
            event(LiveState(kind: .sent, title: String(localized: "Transfer Complete"),
                            detail: String(localized: "\(size) in \(time)")), quietInWindow: true)
        }
    }

    /// A copy that failed (called from the same place that shows the error alert).
    func transferFailed(_ message: String) {
        guard moving || Date().timeIntervalSince(endedAt) < 5 else { return } // not a transfer
        moving = false
        pendingDone?.cancel()
        let firstLine = message.split(separator: "\n").first.map(String.init) ?? message
        event(LiveState(kind: .failed, title: String(localized: "Transfer Failed"), detail: firstLine), quietInWindow: true)
    }

    // MARK: Phones

    /// A phone that was usable is gone (cable pulled, Wi-Fi lost, or USB debugging turned off).
    func disconnected(_ phone: String) {
        let during = moving
        event(LiveState(kind: .disconnected, title: String(localized: "\(phone) Disconnected"),
                        detail: during ? String(localized: "It went away in the middle of a transfer. Check the cable, then try again.")
                                       : String(localized: "Check the cable, or that USB debugging is still on.")))
    }

    /// Names NaruDrop itself put on the phone, so they don't come back as "new photos".
    private var ownFiles = Set<String>()
    func sentToPhone(_ urls: [URL]) {
        for u in urls {
            ownFiles.insert(u.lastPathComponent.precomposedStringWithCanonicalMapping)
            let walker = FileManager.default.enumerator(at: u, includingPropertiesForKeys: nil)
            while let f = walker?.nextObject() as? URL { ownFiles.insert(f.lastPathComponent.precomposedStringWithCanonicalMapping) }
        }
    }

    private var watch: [String: (since: Int, seen: Set<Int>)] = [:], lastLook = Date.distantPast

    /// Looks for photos and videos added on the phones since they were connected (at most every 10 s).
    func lookForNewMedia(_ phones: [Device]) async {
        watch = watch.filter { k, _ in phones.contains { $0.serial == k } } // a phone that comes back starts afresh
        guard enabled, Date().timeIntervalSince(lastLook) >= 10 else { return }
        lastLook = Date()
        for d in phones {
            guard let w = watch[d.serial] else {
                if let now = await bg({ ADB.phoneTime(d.serial) }) { watch[d.serial] = (now, []) }
                continue
            }
            guard let found = await bg({ ADB.newMedia(d.serial, since: w.since) }) else { continue }
            let now = await bg { ADB.phoneTime(d.serial) } ?? w.since
            let fresh = found.filter { !w.seen.contains($0.id) && !ownFiles.contains($0.name) }
            // Look back 2 min next time: a photo still being saved now is added with an earlier time.
            watch[d.serial] = (max(w.since, now - 120), w.seen.union(found.map(\.id)))
            guard let last = fresh.last else { continue }
            let n = fresh.count
            event(LiveState(kind: .newMedia, title: String(localized: "\(n) New on \(d.model)"),
                            detail: n == 1 ? last.name : String(localized: "\(last.name) and \(n - 1) more"), short: "+\(n)"))
        }
    }

    // MARK: Backup

    func backupChecked(_ r: BackupCheck.Result) {
        let safe = r.backedUp.count
        let title = String(localized: "Backup Check Done")
        let detail = safe > 0
            ? String(localized: "\(safe) backed up and safe to clear · \(r.missing.count) not backed up")
            : String(localized: "Nothing is backed up yet · \(r.missing.count) not backed up")
        event(LiveState(kind: .backup, title: title, detail: detail, short: "\(safe)"), quietInWindow: true)
    }

    // MARK: Demo

    /// `--live-demo`: plays every kind of alert in turn without a phone, to check how they look.
    func demo() {
        Task {
            try? await Task.sleep(for: .seconds(3))
            for p in stride(from: 0.0, through: 1.0, by: 0.1) {
                show(LiveState(kind: .transferring, title: String(localized: "Transferring"),
                               detail: "\(Int(p * 230)) MB / 230 MB", short: "\(Int(p * 100))%", progress: p))
                try? await Task.sleep(for: .seconds(1))
            }
            let steps: [LiveState] = [
                LiveState(kind: .sent, title: String(localized: "Transfer Complete"), detail: String(localized: "\("230 MB") in \("11s")")),
                LiveState(kind: .newMedia, title: String(localized: "\(3) New on \("SM S931N")"),
                          detail: String(localized: "\("20261219_101500.jpg") and \(2) more"), short: "+3"),
                LiveState(kind: .backup, title: String(localized: "Backup Check Done"),
                          detail: String(localized: "\(340) backed up and safe to clear · \(12) not backed up"), short: "340"),
                LiveState(kind: .failed, title: String(localized: "Transfer Failed"), detail: "No space left on device"),
                LiveState(kind: .disconnected, title: String(localized: "\("SM S931N") Disconnected"),
                          detail: String(localized: "Check the cable, or that USB debugging is still on.")),
            ]
            for s in steps {
                event(s)
                try? await Task.sleep(for: .seconds(6))
            }
        }
    }

    // MARK: Showing

    private var activity: AnyObject? {
        // While the activity shows, it stands in for NaruDrop's menu bar icon (it carries the same phone icon).
        didSet { setIconShown(activity == nil) }
    }
    /// The MenuBarExtra's `isInserted`. Published rather than kept in UserDefaults: SwiftUI didn't always notice
    /// a UserDefaults change made outside a view, so the icon could stay next to the activity.
    @Published private(set) var iconShown = true
    /// Only real changes are published: SwiftUI writes `isInserted` back, and publishing the same value again
    /// re-renders the scene, which writes it back again, forever.
    func setIconShown(_ shown: Bool) { if iconShown != shown { iconShown = shown } }

    /// Live alerts were switched off: take the activity down now and bring the icon back.
    func turnedOff() {
        endLater?.cancel()
        endNow()
    }
    /// After the system refuses an activity, notifications stand in for a minute instead of asking again every second.
    private var refusedUntil = Date.distantPast
    private var liveUsable: Bool {
        guard Self.liveSupported, Date() >= refusedUntil, #available(macOS 27.3, *) else { return false }
        return ActivityAuthorizationInfo().areActivitiesEnabled
    }
    private var endLater: Task<Void, Never>?
    private var chain: Task<Void, Never>?

    /// Something that happened: shown with an alert, then the Live Activity goes away after a while.
    /// `quietInWindow`: on older macOS, no notification when the NaruDrop window is in front (it already shows it).
    private func event(_ s: LiveState, quietInWindow: Bool = false) {
        guard enabled else { return }
        if liveUsable, #available(macOS 27.3, *) {
            live(s, alert: true)
            endLater?.cancel()
            endLater = Task {
                try? await Task.sleep(for: .seconds(90))
                guard !Task.isCancelled else { return }
                self.endNow()
            }
        } else if !(quietInWindow && NSApp.isActive && model?.windowShown == true) {
            notify(s.title, s.detail)
        }
    }

    /// An ongoing state (files moving): updated in place, no alert; older macOS has the menu bar label for this.
    private func show(_ s: LiveState) {
        guard enabled, liveUsable, #available(macOS 27.3, *) else { return }
        endLater?.cancel()
        live(s, alert: false)
    }

    /// Runs activity work one piece at a time, in order.
    private func serial(_ work: @escaping @MainActor () async -> Void) {
        let prev = chain
        chain = Task { await prev?.value; await work() }
    }

    @available(macOS 27.3, *)
    private func live(_ s: LiveState, alert: Bool) {
        serial {
            let content = ActivityContent(state: s, staleDate: nil)
            if let a = self.activity as? Activity<NaruDropActivity>, a.activityState == .active {
                let cfg = alert ? AlertConfiguration(title: "\(s.title)", body: "\(s.detail)", sound: .default) : nil
                await a.update(content, alertConfiguration: cfg)
            } else {
                do {
                    let a = try Activity.request(attributes: NaruDropActivity(), content: content)
                    self.activity = a
                    // Ended by the system or closed by the user: bring NaruDrop's icon back.
                    Task {
                        for await state in a.activityStateUpdates where state != .active {
                            if self.activity === a { self.activity = nil }
                            break
                        }
                    }
                } catch {
                    NSLog("NaruDrop: Live Activity unavailable (%@); using a notification", "\(error)")
                    self.refusedUntil = Date() + 60
                    if alert { self.notify(s.title, s.detail) }
                }
            }
        }
    }

    private func endNow() {
        guard #available(macOS 27.3, *) else { return }
        serial {
            if let a = self.activity as? Activity<NaruDropActivity> { await a.end(nil, dismissalPolicy: .immediate) }
            self.activity = nil
        }
    }

    @available(macOS 27.3, *)
    nonisolated private static func endLeftovers() async {
        for a in Activity<NaruDropActivity>.activities { await a.end(nil, dismissalPolicy: .immediate) }
    }
}
