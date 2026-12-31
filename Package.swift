// swift-tools-version: 6.0
import PackageDescription

let package = Package(name: "SingScope", platforms: [.macOS(.v14)], targets: [
    .target(name: "Monitor"),
    .target(name: "CoreService", dependencies: ["Monitor"]),
    .executableTarget(name: "SingScope", dependencies: ["Monitor", "CoreService"]),
    .testTarget(name: "CoreServiceTests", dependencies: ["CoreService"]),
    .testTarget(name: "MonitorTests", dependencies: ["Monitor"])
])
