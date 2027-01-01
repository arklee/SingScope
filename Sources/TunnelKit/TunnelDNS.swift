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

    private var saved: DNSBackup?

    public init() {}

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

    /// Selects the first usable physical IPv4 DNS server, skipping loopback, link-local,
    /// IPv6, and virtual TUN/fake-IP ranges (e.g. 198.18.0.0/15, 172.29.255.0/24).
    public static func selectPhysicalDNS(from addresses: [String]) -> String? {
        for raw in addresses {
            let ip = raw.trimmingCharacters(in: .whitespaces)
            let parts = ip.split(separator: ".").compactMap { Int($0) }
            guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { continue }
            if parts[0] == 127 { continue }
            if parts[0] == 169 && parts[1] == 254 { continue }
            if parts[0] == 172 && parts[1] == 29 && parts[2] == 255 { continue }
            if parts[0] == 198 && (parts[1] == 18 || parts[1] == 19) { continue }
            return ip
        }
        return nil
    }

    // MARK: - Physical DNS discovery

    public func detectPhysicalDNS() -> String {
        if let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
            let serviceID = global["PrimaryService"] as? String,
            let dns = SCDynamicStoreCopyValue(
                nil, "State:/Network/Service/\(serviceID)/DNS" as CFString) as? [String: Any],
            let addresses = dns["ServerAddresses"] as? [String],
            let picked = Self.selectPhysicalDNS(from: addresses)
        {
            return picked
        }
        return "223.5.5.5"
    }

    // MARK: - Enable / Restore

    public func enable(tunDNS: String = TunnelProfile.tunDNS) {
        guard let service = try? activeServiceName() else { return }
        if saved == nil, let existingBackup = loadBackup() {
            saved = existingBackup
        }
        if saved == nil {
            let current = (try? run("/usr/sbin/networksetup", ["-getdnsservers", service]))
                .map(Self.parseDNSServers) ?? []
            if current != [tunDNS] {
                let backup = DNSBackup(service: service, servers: current)
                saved = backup
                saveBackup(backup)
            }
        }
        _ = try? run("/usr/sbin/networksetup", ["-setdnsservers", service, tunDNS])
        flushCache()
    }

    public func restore() {
        let backup = saved ?? loadBackup()
        saved = nil
        if let backup {
            applyDNS(service: backup.service, servers: backup.servers)
            try? FileManager.default.removeItem(at: Self.backupURL)
            flushCache()
            return
        }
        // Safety fallback if the backup file was lost: only clear our own TUN DNS address.
        if let service = try? activeServiceName(),
            let out = try? run("/usr/sbin/networksetup", ["-getdnsservers", service]),
            Self.parseDNSServers(out) == [TunnelProfile.tunDNS]
        {
            applyDNS(service: service, servers: [])
            flushCache()
        }
    }

    private func applyDNS(service: String, servers: [String]) {
        if servers.isEmpty {
            _ = try? run("/usr/sbin/networksetup", ["-setdnsservers", service, "Empty"])
        } else {
            _ = try? run("/usr/sbin/networksetup", ["-setdnsservers", service] + servers)
        }
    }

    private func saveBackup(_ backup: DNSBackup) {
        guard let data = try? JSONEncoder().encode(backup) else { return }
        try? data.write(to: Self.backupURL, options: [.atomic])
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: Self.backupURL.path)
    }

    private func loadBackup() -> DNSBackup? {
        guard let data = try? Data(contentsOf: Self.backupURL) else { return nil }
        return try? JSONDecoder().decode(DNSBackup.self, from: data)
    }

    private func flushCache() {
        _ = try? run("/usr/bin/dscacheutil", ["-flushcache"])
        _ = try? run("/usr/bin/killall", ["-HUP", "mDNSResponder"])
    }

    private func activeServiceName() throws -> String {
        let order = try run("/usr/sbin/networksetup", ["-listnetworkserviceorder"])
        for family in ["IPv4", "IPv6"] {
            if let dict = SCDynamicStoreCopyValue(nil, "State:/Network/Global/\(family)" as CFString) as? [String: Any],
                let device = dict["PrimaryInterface"] as? String,
                !["lo", "utun", "tun", "ipsec", "ppp"].contains(where: device.hasPrefix),
                let name = SystemProxyManager.serviceName(forDevice: device, from: order)
            {
                return name
            }
        }
        throw TunnelError("未找到可用的物理网络服务。")
    }

    @discardableResult
    private func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let out = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw TunnelError("\(executable) 调用失败。")
        }
        return String(decoding: data, as: UTF8.self)
    }
}
