import AppKit
import UniformTypeIdentifiers

/// Finder's Share → LimoDrop. The extension is sandboxed and can't reach the phone, so it hands the files to
/// LimoDrop itself, which asks where on the phone to put them.
@objc(ShareViewController)
final class ShareViewController: NSViewController {
    override func loadView() { view = NSView(frame: .zero) }

    override func viewDidLoad() {
        super.viewDidLoad()
        let providers = ((extensionContext?.inputItems as? [NSExtensionItem]) ?? []).flatMap { $0.attachments ?? [] }
            .filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        Task { @MainActor in
            var urls: [URL] = []
            for p in providers {
                if let d = try? await p.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data,
                   let u = URL(dataRepresentation: d, relativeTo: nil) { urls.append(u) }
            }
            // LimoDrop.app/Contents/PlugIns/LimoDropShare.appex
            let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            if !urls.isEmpty {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                _ = try? await NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: cfg)
            }
            extensionContext?.completeRequest(returningItems: nil)
        }
    }
}
