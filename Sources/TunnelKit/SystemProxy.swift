import Foundation
import SystemConfiguration

public struct ProxyEndpoint: Sendable, Equatable {
    public let enabled: Bool
    public let server: String
    public let port: UInt16

    public init(enabled: Bool, server: String, port: UInt16) {
        self.enabled = enabled
        self.server = server
        self.port = port
    }
}

public struct SystemProxySnapshot: Sendable, Equatable {
    public let service: String
    public let web: ProxyEndpoint
    public let secureWeb: ProxyEndpoint
    public let socks: ProxyEndpoint
    public let bypassDomains: [String]
}

public actor SystemProxyManager {
    private static let defaultBypassDomains = [
        "127.0.0.1", "localhost", "*.local", "169.254/16",
        "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
    ]

    private var savedSnapshot: SystemProxySnapshot?
    public var isApplied: Bool { savedSnapshot != nil }
    public var appliedService: String? { savedSnapshot?.service }

    public init() {}

    // MARK: - Pure parsers (easy to unit test without touching host network)

    public static func serviceName(forDevice device: String, from serviceOrderOutput: String) -> String? {
        var currentService: String?
        for rawLine in serviceOrderOutput.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("(*) ") {
                currentService = nil
                continue
            }
            if let range = line.range(of: ") "), line.hasPrefix("(") {
                currentService = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                continue
            }
            if let service = currentService,
                line.contains("Device: \(device)")
            {
                return service
            }
        }
        return nil
    }

    public static func parseProxyState(_ output: String) -> ProxyEndpoint {
        var enabled = false
        var server = ""
        var port: UInt16 = 0
        for rawLine in output.split(separator: "\n") {
            let parts = rawLine.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            let val = parts[1].trimmingCharacters(in: .whitespaces)
            switch key {
            case "enabled": enabled = val.lowercased() == "yes"
            case "server": server = val
            case "port": port = UInt16(val) ?? 0
            default: break
            }
        }
        return ProxyEndpoint(enabled: enabled, server: server, port: port)
    }

    public static func parseBypassDomains(_ output: String) -> [String] {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.localizedCaseInsensitiveContains("There aren't any bypass domains") {
            return []
        }
        return trimmed.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    // MARK: - Enable / Restore

    public func enable(host: String = "127.0.0.1", port: UInt16) throws -> String {
        let service = try savedSnapshot?.service ?? activeServiceName()
        if savedSnapshot == nil {
            savedSnapshot = try capture(service: service)
        }
        let portString = String(port)
        try run(["-setwebproxy", service, host, portString])
        try run(["-setwebproxystate", service, "on"])
        try run(["-setsecurewebproxy", service, host, portString])
        try run(["-setsecurewebproxystate", service, "on"])
        try run(["-setsocksfirewallproxy", service, host, portString])
        try run(["-setsocksfirewallproxystate", service, "on"])
        try run(["-setproxybypassdomains", service] + Self.defaultBypassDomains)
        return service
    }

    public func disable() throws {
        if let snap = savedSnapshot {
            savedSnapshot = nil
            try restore(snap)
            return
        }
        // Fallback safety: only turn off proxies pointing to 127.0.0.1 so we never disturb Surge or other apps.
        guard let service = try? activeServiceName(), let current = try? capture(service: service) else {
            return
        }
        if current.web.enabled && current.web.server == "127.0.0.1" {
            _ = try? run(["-setwebproxystate", service, "off"])
        }
        if current.secureWeb.enabled && current.secureWeb.server == "127.0.0.1" {
            _ = try? run(["-setsecurewebproxystate", service, "off"])
        }
        if current.socks.enabled && current.socks.server == "127.0.0.1" {
            _ = try? run(["-setsocksfirewallproxystate", service, "off"])
        }
    }

    private func capture(service: String) throws -> SystemProxySnapshot {
        let web = Self.parseProxyState(try run(["-getwebproxy", service]))
        let secureWeb = Self.parseProxyState(try run(["-getsecurewebproxy", service]))
        let socks = Self.parseProxyState(try run(["-getsocksfirewallproxy", service]))
        let bypass = Self.parseBypassDomains(try run(["-getproxybypassdomains", service]))
        return SystemProxySnapshot(
            service: service, web: web, secureWeb: secureWeb, socks: socks, bypassDomains: bypass)
    }

    private func restore(_ snap: SystemProxySnapshot) throws {
        try restoreEndpoint(snap.web, setArgs: ["-setwebproxy", snap.service], stateArgs: ["-setwebproxystate", snap.service])
        try restoreEndpoint(
            snap.secureWeb, setArgs: ["-setsecurewebproxy", snap.service],
            stateArgs: ["-setsecurewebproxystate", snap.service])
        try restoreEndpoint(
            snap.socks, setArgs: ["-setsocksfirewallproxy", snap.service],
            stateArgs: ["-setsocksfirewallproxystate", snap.service])
        if snap.bypassDomains.isEmpty {
            _ = try? run(["-setproxybypassdomains", snap.service, "Empty"])
        } else {
            _ = try? run(["-setproxybypassdomains", snap.service] + snap.bypassDomains)
        }
    }

    private func restoreEndpoint(_ ep: ProxyEndpoint, setArgs: [String], stateArgs: [String]) throws {
        if !ep.server.isEmpty && ep.port > 0 {
            _ = try? run(setArgs + [ep.server, String(ep.port)])
        }
        _ = try? run(stateArgs + [ep.enabled ? "on" : "off"])
    }

    private func activeServiceName() throws -> String {
        let order = try run(["-listnetworkserviceorder"])
        for family in ["IPv4", "IPv6"] {
            if let dict = SCDynamicStoreCopyValue(nil, "State:/Network/Global/\(family)" as CFString) as? [String: Any],
                let device = dict["PrimaryInterface"] as? String,
                !["lo", "utun", "tun", "ipsec", "ppp"].contains(where: device.hasPrefix),
                let name = Self.serviceName(forDevice: device, from: order)
            {
                return name
            }
        }
        let services = try run(["-listallnetworkservices"])
        for candidate in ["Wi-Fi", "Ethernet", "USB 10/100/1000 LAN"] {
            if services.split(separator: "\n").contains(where: { $0.trimmingCharacters(in: .whitespaces) == candidate }) {
                return candidate
            }
        }
        throw TunnelError("未找到可用的物理网络服务。")
    }

    @discardableResult
    private func run(_ arguments: [String]) throws -> String {
        let process = Process()
        let out = Pipe()
        let err = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        process.arguments = arguments
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw TunnelError(detail.isEmpty ? "networksetup 调用失败（\(arguments.first ?? "")）。" : detail)
        }
        return String(decoding: data, as: UTF8.self)
    }
}
