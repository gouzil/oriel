// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FixedWindowProbe",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "window-probe", targets: ["FixedWindowProbe"])],
    targets: [
        .executableTarget(name: "FixedWindowProbe"),
        .testTarget(name: "FixedWindowProbeTests", dependencies: ["FixedWindowProbe"])
    ]
)
