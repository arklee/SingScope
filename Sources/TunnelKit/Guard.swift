import Darwin
import Foundation

public enum TunnelGuard {
    // Observe the Darwin auto_route ranges from sing-tun/tun_rules.go.
    // netstat -rn abbreviates IPv4 prefixes, including "1" for 1.0.0.0/8.
    private static let darwinRoutes: [String: String] = {
        var aliases: [String: String] = [:]
        for bit in 0..<8 {
            let first = 1 << bit
            let length = 8 - bit
            let v4 = "\(first).0.0.0/\(length)"
            for suffix in ["", ".0", ".0.0", ".0.0.0"] {
                aliases["\(first)\(suffix)/\(length)"] = v4
            }
            let v6 = String(first << 8, radix: 16) + "::/\(length)"
            aliases[v6] = v6
        }
        aliases["1"] = "1.0.0.0/8"
        return aliases
    }()
    private static let ipv4 = Set(darwinRoutes.values.filter { !$0.contains(":") })
    private static let ipv6 = Set(darwinRoutes.values.filter { $0.contains(":") })
    private static let zeroBased: Set<String> = ["0/1", "0.0/1", "0.0.0.0/1", "::/1"]

    public struct Inspection: Sendable {
        public let conflicts: [String]
        public let missingRoutes: Bool
        public let hasDefault: Bool
        var warnings: [String] {
            conflicts + (missingRoutes ? ["隧道路由不完整"] : [])
        }
    }

    static func analyze(routes: String, own: String? = nil) -> Inspection {
        var result: [String] = []
        var needsIPv6 = false
        var hasDefault = false
        var detected = Set<String>()
        var owned = Set<String>()
        for line in routes.split(separator: "\n") {
            let parts = line.split(whereSeparator: { $0.isWhitespace })
            guard parts.count >= 4, !parts[2].contains("I") else { continue }
            let name = String(parts[3])
            let dest = String(parts[0])
            let split = darwinRoutes[dest]
            if dest == "default", !["lo", "utun", "ppp", "ipsec", "tun"].contains(where: name.hasPrefix) {
                hasDefault = true
                if parts[1].contains(":") { needsIPv6 = true }
            }
            if zeroBased.contains(dest) {
                detected.insert(name)
                continue
            }
            if name == own {
                if let split { owned.insert(split) }
                continue
            }
            if own != nil && name == "lo0" && [TunnelProfile.address, TunnelProfile.address6].contains(dest) {
                continue
            }
            if split != nil
                || (dest == "default" && ["utun", "ppp", "tun", "ipsec"].contains(where: name.hasPrefix))
                || dest.hasPrefix("172.29.255/") || dest.hasPrefix("172.29.255.")
                || dest.hasPrefix("fd8a:7c31:6d25:")
            {
                detected.insert(name)
            }
        }
        if !detected.isEmpty { result.append("已有隧道路由或地址冲突：" + detected.sorted().joined(separator: "、")) }
        return Inspection(
            conflicts: result,
            missingRoutes: own != nil
                && (!ipv4.isSubset(of: owned) || (needsIPv6 && !ipv6.isSubset(of: owned))),
            hasDefault: hasDefault)
    }

    private static func readRoutes() throws -> String {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
        p.arguments = ["-rn"]
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        try p.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0, let text = String(data: output, encoding: .utf8) else {
            throw TunnelError("无法检查网络状态，已取消。")
        }
        return text
    }

    public static func inspect(own: String? = nil) throws -> [String] {
        let report = try inspectNetwork(own: own)
        return report.warnings + (report.hasDefault ? [] : ["未找到物理默认路由"])
    }

    public static func inspectNetwork(own: String?) throws -> Inspection {
        let routes = try readRoutes()
        guard routes.contains("Netif") else { throw TunnelError("无法读取系统路由。") }
        return analyze(routes: routes, own: own)
    }

    public static func check() throws {
        let reasons = try inspect()
        guard reasons.isEmpty else { throw TunnelError(reasons.joined(separator: "；")) }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TunnelError("无法检查端口。") }
        defer { close(fd) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = TunnelProfile.port.bigEndian
        let length = socklen_t(addr.sin_len)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        guard bound == 0 else { throw TunnelError("本机控制器端口 19092 被占用。") }
    }
}
