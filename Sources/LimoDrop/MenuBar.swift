import AppKit
import IOKit
import SwiftUI
@preconcurrency import UserNotifications

/// What happens when a phone is plugged in while the LimoDrop window isn't in front.
enum PlugAction: String, CaseIterable { case ask = "Ask with a Notification", open = "Open LimoDrop", nothing = "Do Nothing" }

/// Keeps LimoDrop in the menu bar after its window closes, watches USB, and brings the window up for a new phone.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let model = AppModel()
    /// Opens the main window; set by the menu bar icon, which is always on screen.
    var openMain: () -> Void = {}
    private var usb: USBWatcher?
    private let background = CommandLine.arguments.contains("--background") // started at login

    func applicationWillFinishLaunching(_ n: Notification) {
        if background { // no Dock icon, and the window closes itself as it appears
            NSApp.setActivationPolicy(.accessory)
            model.startHidden = true
        }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        if LoginItem.isOn { LoginItem.set(true) } // the app may have moved since
        UNUserNotificationCenter.current().delegate = self
        usb = USBWatcher { [weak self] in self?.model.usbPlugged() }
        model.onPlug = { [weak self] d in self?.plugged(d) }
        LiveStatus.shared.model = model
        LiveStatus.shared.notify = { [weak self] title, body in self?.notify(title, body, id: "live") }
        LiveStatus.shared.start()
        if CommandLine.arguments.contains("--live-demo") { LiveStatus.shared.demo() }
        Task { await model.ensureADB(); await model.pollDevices() }
        Task { // once at launch, then daily while LimoDrop waits in the menu bar
            try? await Task.sleep(for: .seconds(5))
            while true {
                if model.autoUpdate { await checkForUpdates(manual: false) }
                try? await Task.sleep(for: .seconds(86_400))
            }
        }
    }

    /// Files from Finder's Share menu (via the share extension) or dropped on the Dock icon: ask where on the phone.
    func application(_ app: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        model.sharing = files
        showMain()
    }

    func applicationWillTerminate(_ n: Notification) { LiveStatus.shared.stop() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Clicking the Dock icon with no window open brings the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showMain() }
        return true
    }

    func showMain() {
        NSApp.setActivationPolicy(.regular)
        NSApp.unhide(nil)
        if let w = NSApp.windows.first(where: { $0.canBecomeMain && $0.isVisible }) { w.makeKeyAndOrderFront(nil) } else { openMain() }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func plugged(_ d: Device) {
        guard !(NSApp.isActive && model.windowShown), model.plugAction != .nothing else { return } // the window already shows it
        if !d.ready {
            notify(String(localized: "Allow USB debugging on the phone"),
                   String(localized: "Tap Allow on the phone (tick “Always allow from this computer” to skip this next time)."))
        } else if model.plugAction == .open {
            model.serial = d.serial
            showMain()
        } else {
            notify(String(localized: "\(d.model) connected"), String(localized: "Click to open it in LimoDrop."), serial: d.serial)
        }
    }

    // MARK: Updates

    private var pendingUpdate: Updater.Release?

    func checkForUpdates(manual: Bool) async {
        guard let rel = await Updater.latest() else {
            if manual { alert(String(localized: "Couldn't check for updates."), String(localized: "Check the internet connection and try again.")) }
            return
        }
        guard Updater.isNewer(rel.version, than: Updater.current) else {
            if manual { alert(String(localized: "LimoDrop is up to date."), String(localized: "Version \(Updater.current)")) }
            return
        }
        if manual || (NSApp.isActive && model.windowShown) { askToUpdate(rel); return }
        pendingUpdate = rel // in the menu bar: a notification, so no dialog pops up out of nowhere
        notify(String(localized: "LimoDrop \(rel.version) is available"), String(localized: "Click to update."), id: "update")
    }

    func askToUpdate(_ rel: Updater.Release) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = String(localized: "LimoDrop \(rel.version) is available")
        a.informativeText = String(localized: "You have \(Updater.current). LimoDrop downloads the update, replaces itself and opens again.")
        a.addButton(withTitle: String(localized: "Update"))
        a.addButton(withTitle: String(localized: "Later"))
        a.addButton(withTitle: String(localized: "What's New"))
        switch a.runModal() {
        case .alertFirstButtonReturn:
            model.busy = String(localized: "Downloading the update…")
            Task {
                let err = await Updater.install(rel)
                model.busy = nil
                if let err { alert(String(localized: "Couldn't update"), err) } else { NSApp.terminate(nil) }
            }
        case .alertThirdButtonReturn: NSWorkspace.shared.open(rel.page)
        default: break
        }
    }

    private func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }

    /// macOS asks once whether LimoDrop may show notifications.
    private func notify(_ title: String, _ body: String, serial: String? = nil, id: String = "plug") {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        if let serial { c.userInfo = ["serial": serial] }
        let req = UNNotificationRequest(identifier: id, content: c, trigger: nil) // a newer one replaces the last
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { ok, _ in if ok { center.add(req) } }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler done: @escaping () -> Void) {
        let serial = response.notification.request.content.userInfo["serial"] as? String
        let isUpdate = response.notification.request.identifier == "update"
        Task { @MainActor in
            if isUpdate, let rel = pendingUpdate { askToUpdate(rel); done(); return }
            if let serial, model.devices.contains(where: { $0.serial == serial && $0.ready }) { model.serial = serial }
            showMain()
            done()
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }
}

/// Calls back when any USB device is plugged in, so a new phone is noticed at once without polling adb quickly.
final class USBWatcher {
    private let onAdd: () -> Void
    private let port = IONotificationPortCreate(kIOMainPortDefault)
    private var iterator: io_iterator_t = 0

    init(onAdd: @escaping () -> Void) {
        self.onAdd = onAdd
        IONotificationPortSetDispatchQueue(port, .main)
        let me = Unmanaged.passUnretained(self).toOpaque()
        IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, IOServiceMatching("IOUSBHostDevice"), { ctx, it in
            let w = Unmanaged<USBWatcher>.fromOpaque(ctx!).takeUnretainedValue()
            w.drain(it)
            w.onAdd()
        }, me, &iterator)
        drain(iterator) // arms the notification; devices already plugged in don't count
    }

    private func drain(_ it: io_iterator_t) {
        while case let o = IOIteratorNext(it), o != 0 { IOObjectRelease(o) }
    }
}

/// "Open at login": a LaunchAgent that starts LimoDrop hidden, in the menu bar only.
enum LoginItem {
    static let plist = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/app.limodrop.login.plist")
    static var isOn: Bool { FileManager.default.fileExists(atPath: plist.path) }

    static func set(_ on: Bool) {
        guard on else { try? FileManager.default.removeItem(at: plist); return }
        let job: NSDictionary = ["Label": "app.limodrop.login", "RunAtLoad": true,
                                 "ProgramArguments": ["/usr/bin/open", "-j", "-g", "-a", Bundle.main.bundlePath, "--args", "--background"]]
        try? FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        job.write(to: plist, atomically: true)
    }
}

/// The menu bar icon. It also hands the app delegate a way to open the window, since it's always on screen.
struct MenuIcon: View {
    @Environment(\.openWindow) private var openWindow
    @StateObject private var ticker = TransferTicker()
    let delegate: AppDelegate
    var body: some View {
        // While files move, the menu bar shows how far along and how long is left, even with the window closed.
        Group {
            if let t = ticker.now, t.total > 0 {
                Image(systemName: "arrow.up.arrow.down.circle")
                Text(ticker.label(t))
            } else {
                Image(systemName: "iphone.gen3")
            }
        }
        .onAppear { delegate.openMain = { openWindow(id: "main") } }
    }
}

/// Republishes the running copy once a second, for the menu bar label.
@MainActor
final class TransferTicker: ObservableObject {
    @Published var now: Transfers.Snapshot?
    private var timer: Timer?
    init() {
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { let s = Transfers.shared.last; if self?.now != s { self?.now = s } }
        }
    }
    /// "45% · 2 min"
    func label(_ t: Transfers.Snapshot) -> String {
        var s = "\(Int(t.fraction * 100))%"
        if let r = t.remaining {
            s += " · " + Duration.seconds(r < 60 ? max(1, r.rounded()) : (r / 60).rounded() * 60)
                .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 1))
        }
        return s
    }
}

struct MenuContent: View {
    @EnvironmentObject var model: AppModel
    let delegate: AppDelegate
    var body: some View {
        Button("Open LimoDrop") { delegate.showMain() }
        if let t = Transfers.shared.last {
            if t.total > 0 { Text("\(Int(t.fraction * 100))% · \(t.summary)") }
            Button("Stop Transfer") { Transfers.shared.cancel() }
        }
        Divider()
        let ready = model.devices.filter(\.ready)
        if ready.isEmpty { Text("No phone connected") }
        ForEach(ready) { d in
            Button { model.serial = d.serial; delegate.showMain() } label: { Label(d.model, systemImage: d.wireless ? "wifi" : "cable.connector") }
        }
        Divider()
        Picker("When a Phone Is Plugged In", selection: $model.plugAction) {
            ForEach(PlugAction.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
        }
        Toggle(LiveStatus.liveSupported ? LocalizedStringKey("Live Activities in the Menu Bar") : "Notify When Transfers and Checks Finish", isOn: $model.liveAlerts)
        Toggle("Open at Login (in the Menu Bar)", isOn: $model.openAtLogin)
        Button("Add to Finder's Share Menu…") { ShareMenu.openSettings() }
        Divider()
        Button("Check for Updates…") { Task { await delegate.checkForUpdates(manual: true) } }
        Toggle("Check for Updates Automatically", isOn: $model.autoUpdate)
        Divider()
        Button("Quit LimoDrop") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}
