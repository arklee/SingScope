import Darwin
import Foundation
import SystemConfiguration

public enum TunnelGuard {
    static func splitRoute(_ destination: String) -> Int? {
        switch destination {
        case "0/1", "0.0/1", "0.0.0.0/1": return 0
        case "128.0/1", "128/1", "128.0.0.0/1": return 1
        case "::/1": return 2
        case "8000::/1": return 3
        default: return nil
        }
    }

    public struct Inspection: Sendable {
        public let conflicts: [String]
        public let missingRoutes: Bool
        public let hasDefault: Bool
        var warnings: [String] {
            conflicts + (missingRoutes ? ["隧道没有完整接管 IPv4 和 IPv6 路由"] : [])
        }
    }

    public static func blockers(surge: Bool, proxy: Bool, routes: String, own: String? = nil) -> [String] {
        analyze(surge: surge, proxy: proxy, routes: routes, own: own).warnings
    }

    static func analyze(surge: Bool, proxy: Bool, routes: String, own: String? = nil) -> Inspection {
        var result: [String] = []
        if surge { result.append("Surge 正在运行") }
        if proxy { result.append("系统代理或自动代理已开启") }
        var hasDefault = false
        var detected = Set<String>()
        var owned = Set<Int>()
        for line in routes.split(separator: "\n") {
            let parts = line.split(whereSeparator: { $0.isWhitespace })
            guard parts.count >= 4, !parts[2].contains("I") else { continue }
            let name = String(parts[3])
            let dest = String(parts[0])
            let split = splitRoute(dest)
            if dest == "default", !["lo", "utun", "ppp", "ipsec", "tun"].contains(where: name.hasPrefix) {
                hasDefault = true
            }
            if name == own {
                if let split { owned.insert(split) }
                continue
            }
            if own != nil && name == "lo0" && [TunnelProfile.address, TunnelProfile.address6].contains(dest) {
                continue
            }
            let subrange =
                name.hasPrefix("utun") && dest.split(separator: "/").count == 2
                && (Int(dest.split(separator: "/").last ?? "") ?? 128) <= 8
            if split != nil || subrange
                || (dest == "default" && ["utun", "ppp", "tun", "ipsec"].contains(where: name.hasPrefix))
                || dest.hasPrefix("172.29.255/") || dest.hasPrefix("172.29.255.")
                || dest.hasPrefix("fd8a:7c31:6d25:")
            {
                detected.insert(name)
            }
        }
        if !detected.isEmpty { result.append("已有隧道路由或地址冲突：" + detected.sorted().joined(separator: "、")) }
        return Inspection(
            conflicts: result, missingRoutes: own != nil && owned.count != 4, hasDefault: hasDefault)
    }

    private static func read(_ bin: String, _ args: [String], allowEmpty: Bool = false) throws -> String {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        try p.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if allowEmpty && p.terminationStatus == 1 { return "" }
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
        let surge = try !read("/usr/bin/pgrep", ["-ix", "Surge"], allowEmpty: true).isEmpty
        guard let proxy = SCDynamicStoreCopyProxies(nil) as? [String: Any] else {
            throw TunnelError("无法读取系统代理。")
        }
        let enabled = [
            "HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable",
        ]
        .contains { (proxy[$0] as? NSNumber)?.boolValue == true }
        let routes =
            try read("/usr/sbin/netstat", ["-rn", "-f", "inet"]) + "\n"
            + read("/usr/sbin/netstat", ["-rn", "-f", "inet6"])
        guard routes.contains("Netif") else { throw TunnelError("无法读取系统路由。") }
        return analyze(surge: surge, proxy: enabled, routes: routes, own: own)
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
