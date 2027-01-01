import Foundation

public struct ProxyEndpoint: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let server: String
    public let port: UInt16

    public init(enabled: Bool, server: String, port: UInt16) {
        self.enabled = enabled
        self.server = server
        self.port = port
    }
}

public struct SystemProxySnapshot: Codable, Sendable, Equatable {
    public let service: String
    public let web: ProxyEndpoint
    public let secureWeb: ProxyEndpoint
    public let socks: ProxyEndpoint
    public let bypassDomains: [String]
    // Absent in older backup files.
    var applied: ProxyEndpoint?
    var pendingDisable: [String]?
}

public actor SystemProxyManager {
    private static let defaultBypassDomains = [
        "127.0.0.1", "localhost", "*.local", "169.254/16",
        "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
    ]

    private let backup: NetworkBackup<SystemProxySnapshot>
    private let network: NetworkSettings
    private var pendingMigration: ProxyEndpoint?

    public init(
        backupURL: URL = URL.applicationSupportDirectory.appending(path: "SingScope/proxy-backup.json")
    ) {
        self.init(backupURL: backupURL, network: .live)
    }

    init(backupURL: URL, network: NetworkSettings) {
        backup = NetworkBackup(url: backupURL)
        self.network = network
    }

    // MARK: - Pure parsers

    public static func serviceName(forDevice device: String, from serviceOrderOutput: String)
        -> String?
    {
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
                line.hasSuffix("Device: \(device))")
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
        if trimmed.isEmpty
            || trimmed.localizedCaseInsensitiveContains("There aren't any bypass domains")
        {
            return []
        }
        return trimmed.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static let types = ["webproxy", "securewebproxy", "socksfirewallproxy"]

    private func endpoint(_ type: String, service: String, takingOver: Bool = false) throws
        -> ProxyEndpoint
    {
        let raw = try network.run(["-get" + type, service])
        guard raw.hasPrefix("Enabled: Yes") || raw.hasPrefix("Enabled: No"),
            raw.contains("Server:"), raw.contains("Port:")
        else {
            throw TunnelError("无法读取 \(service) 的系统代理设置。")
        }
        if takingOver && raw.contains("Authenticated Proxy Enabled: 1") {
            throw TunnelError("检测到需要认证的系统代理，无法完整备份凭据，已取消接管。")
        }
        return Self.parseProxyState(raw)
    }

    private func bypass(_ service: String) throws -> [String] {
        Self.parseBypassDomains(try network.run(["-getproxybypassdomains", service]))
    }

    private func capture(_ service: String, takingOver: Bool = false) throws -> SystemProxySnapshot {
        try SystemProxySnapshot(
            service: service, web: endpoint("webproxy", service: service, takingOver: takingOver),
            secureWeb: endpoint("securewebproxy", service: service, takingOver: takingOver),
            socks: endpoint("socksfirewallproxy", service: service, takingOver: takingOver),
            bypassDomains: bypass(service))
    }

    private func matches(_ snap: SystemProxySnapshot, _ target: ProxyEndpoint) -> Bool {
        [snap.web, snap.secureWeb, snap.socks].allSatisfy { $0 == target }
    }

    public func enable(host: String = "127.0.0.1", port: UInt16) throws -> String {
        pendingMigration = nil
        let service = try network.primary()
        let target = ProxyEndpoint(enabled: true, server: host, port: port)
        if let previous = try backup.load() {
            if previous.service == service, previous.applied == target,
                matches(try capture(service), target)
            {
                return service
            }
            try disable()
        }
        var original = try capture(service, takingOver: true)
        original.applied = target
        try backup.save(original)
        do {
            for type in Self.types {
                _ = try network.run(["-set" + type, service, host, String(port)])
                _ = try network.run(["-set" + type + "state", service, "on"])
            }
            _ = try network.run(["-setproxybypassdomains", service] + Self.defaultBypassDomains)
            guard matches(try capture(service), target) else { throw TunnelError("系统代理未生效。") }
            return service
        } catch {
            let cause = error.localizedDescription
            do { try disable() } catch {
                throw TunnelError(cause + " 还原失败：" + error.localizedDescription)
            }
            throw TunnelError(cause)
        }
    }

    /// Recheck on wake and migrate only a lease we still own. Never override a manual change.
    public func reconcile(port: UInt16) throws -> String? {
        if let pendingMigration, pendingMigration.port == port {
            return try migrate(pendingMigration)
        }
        guard let snap = try backup.load(), let applied = snap.applied, applied.port == port else {
            return nil
        }
        let current = try capture(snap.service)
        guard matches(current, applied) else {
            try disable()
            return nil
        }
        if try network.primary() == snap.service { return snap.service }
        return try migrate(applied)
    }

    private func migrate(_ applied: ProxyEndpoint) throws -> String {
        do {
            let service = try enable(host: applied.server, port: applied.port)
            pendingMigration = nil
            return service
        } catch {
            // The old service may already have been restored. Retry a transient failure
            // on the destination without treating the absent backup as an external edit.
            pendingMigration = applied
            throw error
        }
    }

    public func disable() throws {
        pendingMigration = nil
        guard var original = try backup.load() else { return }
        let service = original.service
        // Legacy backups didn't record a port. Only accept a complete default installation.
        let target =
            original.applied
            ?? ProxyEndpoint(enabled: true, server: "127.0.0.1", port: TunnelProfile.defaultMixedPort)
        if original.applied == nil {
            let current = try capture(service)
            guard matches(current, target), current.bypassDomains == Self.defaultBypassDomains else {
                throw TunnelError("旧版系统代理备份缺少接管端口，无法确认归属。请检查 \(service) 和 proxy-backup.json。")
            }
            original.applied = target
            try backup.save(original)
        }
        var failures: [String] = []
        for (type, prior) in zip(Self.types, [original.web, original.secureWeb, original.socks]) {
            do {
                let current = try endpoint(type, service: service)
                guard current != prior else { continue }
                let pendingOff =
                    original.pendingDisable?.contains(type) == true && !prior.enabled
                    && current.enabled && current.server == prior.server && current.port == prior.port
                guard current == target || pendingOff else { continue }
                if !pendingOff, !prior.server.isEmpty, prior.port > 0 {
                    if !prior.enabled {
                        original.pendingDisable = (original.pendingDisable ?? []) + [type]
                        try backup.save(original)
                    }
                    _ = try network.run(["-set" + type, service, prior.server, String(prior.port)])
                }
                _ = try network.run(["-set" + type + "state", service, prior.enabled ? "on" : "off"])
                let restored = try endpoint(type, service: service)
                guard restored == prior || (!prior.enabled && !restored.enabled && prior.server.isEmpty)
                else {
                    throw TunnelError("还原校验失败")
                }
            } catch { failures.append(type) }
        }
        do {
            if try bypass(service) == Self.defaultBypassDomains,
                original.bypassDomains != Self.defaultBypassDomains
            {
                let values = original.bypassDomains.isEmpty ? ["Empty"] : original.bypassDomains
                _ = try network.run(["-setproxybypassdomains", service] + values)
                guard try bypass(service) == original.bypassDomains else { throw TunnelError("还原校验失败") }
            }
        } catch { failures.append("绕过列表") }
        guard failures.isEmpty else {
            throw TunnelError("\(service) 代理恢复失败（\(failures.joined(separator: "、"))），已保留备份，请重试修复网络。")
        }
        try backup.clear()
    }
}
