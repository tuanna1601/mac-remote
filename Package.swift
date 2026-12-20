// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MacRemote",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "DesktopCore"),
        .executableTarget(name: "Benchmark", dependencies: ["DesktopCore"]),
        .executableTarget(name: "MacRemote", dependencies: ["DesktopCore"]),
        .testTarget(name: "DesktopCoreTests", dependencies: ["DesktopCore", "MacRemote"])
    ]
)
