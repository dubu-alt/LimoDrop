// swift-tools-version:5.9
import PackageDescription

/// ActivityKit (Live Activities in the menu bar) exists only on macOS 27.3 and later. Weak linking lets LimoDrop
/// still open on macOS 14–27.2, where the framework is missing; the code checks `#available` before using it.
let weakActivityKit: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-weak_framework", "-Xlinker", "ActivityKit"])]

let package = Package(
    name: "LimoDrop",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "LimoDrop", dependencies: ["LimoDropLiveShared"], linkerSettings: weakActivityKit),
        // Finder's Share menu entry, packed into LimoDrop.app/Contents/PlugIns by build.sh.
        .executableTarget(name: "LimoDropShare", linkerSettings: [.unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])]),
        // The Live Activity's look (a WidgetKit extension), packed next to it by build.sh. Like every app extension
        // (and as Xcode does), it starts in NSExtensionMain; starting in WidgetBundle's own main crashes at launch.
        .executableTarget(name: "LimoDropLive", dependencies: ["LimoDropLiveShared"],
                          linkerSettings: weakActivityKit + [.unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])]),
        // What the app and the widget both need to agree on.
        .target(name: "LimoDropLiveShared", linkerSettings: weakActivityKit),
    ]
)
