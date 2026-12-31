// swift-tools-version: 6.0
import PackageDescription

let package = Package(name: "SingScope", platforms: [.macOS(.v14)], targets: [
    .target(name: "Monitor"),
    .executableTarget(name: "SingScope", dependencies: ["Monitor"]),
    .testTarget(name: "MonitorTests", dependencies: ["Monitor"])
])
