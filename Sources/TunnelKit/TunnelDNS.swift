import Foundation
import SystemConfiguration

public struct DNSBackup: Codable, Sendable, Equatable {
    public let service: String
    public let servers: [String]
}

/// Manages temporary macOS system DNS redirection into the TUN interface (172.29.255.2)
/// so DNS queries are handled by sing-box `hijack-dns` instead of bypassing via LAN DHCP DNS.
/// Only intended to be called by the root TunnelDaemon.
public actor TunnelDNSManager {
    private static let backupURL = URL(
        fileURLWithPath: "/Library/PrivilegedHelperTools/\(TunnelID.service)/dns-backup.json")

    private let backup: NetworkBackup<DNSBackup>
    private let network: NetworkSettings

    public init() {
        self.init(backupURL: Self.backupURL, network: .live)
    }

    init(backupURL: URL, network: NetworkSettings) {
        backup = NetworkBackup(url: backupURL)
        self.network = network
    }

    // MARK: - Pure helpers

    public static func parseDNSServers(_ output: String) -> [String] {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.localizedCaseInsensitiveContains("There aren't any DNS Servers") {
            return []
        }
        return trimmed.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Exclude virtual resolvers only for upstream selection. Backups retain the exact user settings.
    public static func sanitizeOriginalDNS(_ servers: [String]) -> [String] {
        servers.filter { raw in
            let ip = raw.trimmingCharacters(in: .whitespaces)
            let parts = ip.split(separator: ".").compactMap { Int($0) }
            guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else {
                return true  // keep non-IPv4 entries (e.g. valid IPv6 DNS)
            }
            if parts[0] == 127 { return false }
            if parts[0] == 172 && parts[1] == 29 && parts[2] == 255 { return false }
            if parts[0] == 198 && (parts[1] == 18 || parts[1] == 19) { return false }
            return true
        }
    }

    /// Prefer IPv4 but allow a routable IPv6 resolver on IPv6-only networks.
    public static func selectPhysicalDNS(from addresses: [String]) -> String? {
        var ipv6: String?
        for raw in sanitizeOriginalDNS(addresses) {
            let ip = raw.trimmingCharacters(in: .whitespaces).lowercased()
            var v4 = in_addr()
            var v6 = in6_addr()
            if inet_pton(AF_INET, ip, &v4) == 1, !ip.hasPrefix("169.254."), ip != "0.0.0.0" { return ip }
            if ipv6 == nil, inet_pton(AF_INET6, ip, &v6) == 1,
                ip != "::", ip != "::1", !ip.hasPrefix("fe80:"), !ip.hasPrefix("fd8a:7c31:6d25:")
            {
                ipv6 = ip
            }
        }
        return ipv6
    }

    // MARK: - Physical DNS discovery

    public func detectPhysicalDNS() -> String {
        if let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString)
            as? [String: Any],
            let serviceID = global["PrimaryService"] as? String,
            let dns = SCDynamicStoreCopyValue(
                nil, "State:/Network/Service/\(serviceID)/DNS" as CFString) as? [String: Any],
            let addresses = dns["ServerAddresses"] as? [String],
            let picked = Self.selectPhysicalDNS(from: addresses)
        {
            return picked
        }
        // Manual DNS can obscure the service resolver while our override is installed.
        if let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString)
            as? [String: Any],
            let serviceID = global["PrimaryService"] as? String,
            let lease = SCDynamicStoreCopyValue(
                nil, "State:/Network/Service/\(serviceID)/DHCP" as CFString) as? [String: Any],
            let bytes = lease["Option_6"] as? Data
        {
            let servers = stride(from: 0, to: bytes.count - 3, by: 4).map { index in
                bytes[index..<(index + 4)].map(String.init).joined(separator: ".")
            }
            if let dns = Self.selectPhysicalDNS(from: servers) { return dns }
        }
        if let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv6" as CFString)
            as? [String: Any],
            let serviceID = global["PrimaryService"] as? String,
            let dns = SCDynamicStoreCopyValue(nil, "State:/Network/Service/\(serviceID)/DNS" as CFString)
                as? [String: Any],
            let addresses = dns["ServerAddresses"] as? [String],
            let picked = Self.selectPhysicalDNS(from: addresses)
        {
            return picked
        }
        return "223.5.5.5"
    }

    private func read(_ service: String) throws -> [String] {
        let raw = try network.run(["-getdnsservers", service])
        let result = Self.parseDNSServers(raw)
        guard !raw.isEmpty,
            result.allSatisfy({ value in
                var v4 = in_addr()
                var v6 = in6_addr()
                let ip = String(value.prefix { $0 != "%" })
                return inet_pton(AF_INET, ip, &v4) == 1 || inet_pton(AF_INET6, ip, &v6) == 1
            })
        else { throw TunnelError("无法读取 \(service) 的 DNS 设置。") }
        return result
    }

    private func apply(_ servers: [String], service: String) throws {
        _ = try network.run(["-setdnsservers", service] + (servers.isEmpty ? ["Empty"] : servers))
        guard try read(service) == servers else { throw TunnelError("\(service) DNS 写入校验失败。") }
        network.flush()
    }

    public func enable() throws {
        let service = try network.primary()
        if let previous = try backup.load() {
            if previous.service == service {
                guard try read(service) == [TunnelProfile.tunDNS] else {
                    throw TunnelError("系统 DNS 已由其他程序更改，已放弃接管。")
                }
                return
            }
            try restore()
        }
        let current = try read(service)
        guard current != [TunnelProfile.tunDNS] else {
            throw TunnelError("系统仍有未确认归属的隧道 DNS，请检查网络设置。")
        }
        try backup.save(DNSBackup(service: service, servers: current))
        do { try apply([TunnelProfile.tunDNS], service: service) } catch {
            let cause = error.localizedDescription
            try restore()
            throw TunnelError(cause)
        }
    }

    public func restore() throws {
        guard let original = try backup.load() else { return }
        do {
            if try read(original.service) == [TunnelProfile.tunDNS] {
                try apply(original.servers, service: original.service)
            }
            try backup.clear()
        } catch {
            throw TunnelError("\(original.service) DNS 恢复失败，已保留备份。\(error.localizedDescription)")
        }
    }
}
