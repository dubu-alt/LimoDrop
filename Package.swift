// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "LimoDrop",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "LimoDrop"),
        // Finder's Share menu entry, packed into LimoDrop.app/Contents/PlugIns by build.sh.
        .executableTarget(name: "LimoDropShare", linkerSettings: [.unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])]),
    ]
)
