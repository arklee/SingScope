// swift-tools-version: 6.0
import PackageDescription

let package = Package(name: "SingScope", platforms: [.macOS(.v14)], targets: [
    .target(name: "Monitor"),
    .target(name: "CoreService", dependencies: ["Monitor"]),
    .target(name: "TunnelKit", dependencies: ["Monitor"]),
    .executableTarget(name: "TunnelDaemon", dependencies: ["TunnelKit"]),
    .executableTarget(name: "SingScope", dependencies: ["Monitor", "CoreService", "TunnelKit"]),
    .testTarget(name: "TunnelKitTests", dependencies: ["TunnelKit", "TunnelDaemon", "Monitor"]),
    .testTarget(name: "CoreServiceTests", dependencies: ["CoreService"]),
    .testTarget(name: "MonitorTests", dependencies: ["Monitor"])
])
