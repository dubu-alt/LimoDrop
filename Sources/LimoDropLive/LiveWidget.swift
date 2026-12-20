import SwiftUI
import WidgetKit
import LimoDropLiveShared
#if canImport(ActivityKit)
import ActivityKit
#endif

/// The widget extension that draws LimoDrop's Live Activity in the menu bar (macOS 27.3 and later).
/// On older macOS the bundle is empty and the extension is never loaded (its Info.plist asks for 27.3).
@main
struct LimoDropLiveBundle: WidgetBundle {
    var body: some Widget {
        if #available(macOS 27.3, *) { LimoDropLiveWidget() }
    }
}

@available(macOS 27.3, *)
struct LimoDropLiveWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LimoDropActivity.self) { context in
            LiveCard(state: context.state).padding(14)
        } dynamicIsland: { context in
            let s = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { LiveIcon(kind: s.kind).font(.title2) }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.title).font(.headline).lineLimit(1)
                        Text(s.detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) { if !s.short.isEmpty { Text(s.short).font(.headline.monospacedDigit()) } }
                DynamicIslandExpandedRegion(.bottom) { if let p = s.progress { ProgressView(value: p).tint(LiveIcon.tint(s.kind)) } }
            } compactLeading: {
                EmptyView()
            } compactTrailing: {
                // LimoDrop's own menu bar icon (hidden while this shows) with what's happening beside it, as one piece:
                // the icon grows into the activity. In one slot because the Mac menu bar doesn't always draw the leading one.
                HStack(spacing: 4) {
                    Image(systemName: s.kind == .disconnected ? "iphone.slash" : "iphone.gen3")
                    Image(systemName: s.kind.badge).foregroundStyle(LiveIcon.tint(s.kind))
                    if !s.short.isEmpty { Text(s.short).monospacedDigit() }
                }
                // Its own full width, so the pill makes room for "+1" or "340" instead of cutting it to "…".
                .fixedSize()
            } minimal: {
                Image(systemName: "iphone.gen3").foregroundStyle(LiveIcon.tint(s.kind))
            }
            .keylineTint(LiveIcon.tint(s.kind))
        }
    }
}

struct LiveCard: View {
    let state: LiveState
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            LiveIcon(kind: state.kind).font(.title)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(state.title).font(.headline).lineLimit(1)
                    Spacer()
                    if !state.short.isEmpty { Text(state.short).font(.headline.monospacedDigit()) }
                }
                Text(state.detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                if let p = state.progress { ProgressView(value: p).tint(LiveIcon.tint(state.kind)) }
            }
        }
    }
}

struct LiveIcon: View {
    let kind: LiveKind
    var body: some View { Image(systemName: kind.symbol).foregroundStyle(Self.tint(kind)) }
    static func tint(_ k: LiveKind) -> Color {
        switch k {
        case .transferring: .blue
        case .sent, .backup: .green
        case .failed, .disconnected: .orange
        case .stopped: .secondary
        case .newMedia: .purple
        }
    }
}
