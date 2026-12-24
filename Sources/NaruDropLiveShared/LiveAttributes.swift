import Foundation
#if canImport(ActivityKit)
import ActivityKit
#endif

/// What the menu bar's Live Activity is showing. The app writes the words (already localized); the widget only draws them.
public enum LiveKind: String, Codable, Hashable, Sendable {
    case transferring, sent, failed, stopped, newMedia, backup, disconnected

    /// SF Symbol for the compact (menu bar) and expanded views.
    public var symbol: String {
        switch self {
        case .transferring: "arrow.up.arrow.down.circle.fill"
        case .sent: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .stopped: "stop.circle.fill"
        case .newMedia: "photo.badge.plus"
        case .backup: "checkmark.shield.fill"
        case .disconnected: "cable.connector.slash"
        }
    }

    /// The small sign next to the phone icon in the menu bar, where the activity takes the place of NaruDrop's icon.
    public var badge: String {
        switch self {
        case .transferring: "arrow.up.arrow.down"
        case .sent: "checkmark"
        case .failed: "exclamationmark.triangle.fill"
        case .stopped: "stop.fill"
        case .newMedia: "photo"
        case .backup: "checkmark.shield.fill"
        case .disconnected: "cable.connector.slash"
        }
    }
}

/// The words and numbers of one moment of the Live Activity.
public struct LiveState: Codable, Hashable, Sendable {
    public var kind: LiveKind
    public var title: String
    public var detail: String
    /// Short text next to the icon in the menu bar: "45%", "+3", "340".
    public var short: String
    /// 0...1 while files move; nil otherwise.
    public var progress: Double?

    public init(kind: LiveKind, title: String, detail: String, short: String = "", progress: Double? = nil) {
        (self.kind, self.title, self.detail, self.short, self.progress) = (kind, title, detail, short, progress)
    }
}

#if canImport(ActivityKit)
/// Shared by NaruDrop (which starts and updates the activity) and NaruDropLive (which draws it).
/// ActivityKit finds the widget for an activity by this type, so both sides must use this one definition.
@available(macOS 27.3, *)
public struct NaruDropActivity: ActivityAttributes {
    public typealias ContentState = LiveState
    public var app: String
    public init(app: String = "NaruDrop") { self.app = app }
}
#endif
