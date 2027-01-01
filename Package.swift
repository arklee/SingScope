// swift-tools-version: 6.0
import PackageDescription

let package = Package(name: "SingScope", platforms: [.macOS(.v14)], targets: [
    .target(name: "Monitor"),
    .target(name: "TunnelKit", dependencies: ["Monitor"]),
    .executableTarget(name: "TunnelDaemon", dependencies: ["TunnelKit"]),
    .executableTarget(name: "SingScope", dependencies: ["Monitor", "TunnelKit"]),
    .testTarget(name: "TunnelKitTests", dependencies: ["TunnelKit", "TunnelDaemon", "Monitor"]),
    .testTarget(name: "AppTests", dependencies: ["SingScope", "TunnelKit", "Monitor"]),
    .testTarget(name: "MonitorTests", dependencies: ["Monitor"])
])
