import Foundation
import SystemConfiguration

package protocol LinkSource: Sendable {
    var time: Double { get }
    var uptime: Double { get }
    var generation: Int { get }
    func fingerprint() -> String?
}

/// Ignore utun and scoped defaults. Watch the underlying interfaces even when
/// the application is closed and the system's preferred path is the tunnel.
package final class LinkMonitor: LinkSource {
    private let continuous = ContinuousClock.now
    private let awake = SuspendingClock.now
    private nonisolated(unsafe) let store: SCDynamicStore?
    private let revision: Revision

    private final class Revision: @unchecked Sendable {
        let lock = NSLock()
        private var changes = 0
        var generation: Int { lock.withLock { changes } }
        private var counts: [String: Int] = [:]
        func bump(_ keys: [String]) {
            lock.withLock {
                changes &+= 1
                for key in keys {
                    let components = key.split(separator: "/")
                    guard components.count == 5 else { continue }
                    counts[String(components[3]), default: 0] &+= 1
                }
            }
        }
        func value(_ name: String) -> Int { lock.withLock { counts[name] ?? 0 } }
    }

    package init() {
        let revision = Revision()
        self.revision = revision
        var context = SCDynamicStoreContext(
            version: 0,
            info: Unmanaged.passUnretained(revision).toOpaque(),
            retain: { ptr in
                _ = Unmanaged<Revision>.fromOpaque(ptr).retain()
                return ptr
            },
            release: { ptr in Unmanaged<Revision>.fromOpaque(ptr).release() },
            copyDescription: nil)
        store = SCDynamicStoreCreate(
            nil, "SingScope.link" as CFString,
            { _, keys, info in
                if let info {
                    Unmanaged<Revision>.fromOpaque(info).takeUnretainedValue().bump(keys as? [String] ?? [])
                }
            }, &context)
        if let store {
            // Catch quick down/up and roaming even when the DHCP lease is unchanged.
            let patterns = [
                "State:/Network/Interface/en[0-9]+/Link$", "State:/Network/Global/IPv[46]$",
                "State:/Network/Interface/utun[0-9]+/IPv[46]$",
                "State:/Network/Service/[^/]+/DNS$", "Setup:/Network/Service/[^/]+/Proxies$",
                "Setup:/Network/Service/[^/]+/DNS$",
            ]
            SCDynamicStoreSetNotificationKeys(store, nil, patterns as CFArray)
            SCDynamicStoreSetDispatchQueue(store, DispatchQueue(label: "SingScope.network"))
        }
    }

    deinit { if let store { SCDynamicStoreSetDispatchQueue(store, nil) } }

    package var generation: Int { revision.generation }
    package var time: Double { seconds(continuous.duration(to: .now)) }
    package var uptime: Double { seconds(awake.duration(to: .now)) }

    private func seconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    private func values(_ key: String) -> [String: Any] {
        SCDynamicStoreCopyValue(store, ("State:/Network/" + key) as CFString) as? [String: Any] ?? [:]
    }

    /// The fingerprint stays in memory. Never log SSIDs, addresses or DNS servers.
    package func fingerprint() -> String? {
        var fields: [String] = []
        for family in ["IPv4", "IPv6"] {
            let global = values("Global/" + family)
            guard let name = global["PrimaryInterface"] as? String,
                !["lo", "utun", "tun", "ipsec", "ppp"].contains(where: name.hasPrefix),
                values("Interface/" + name + "/Link")["Active"] as? Bool != false
            else { continue }
            let addresses = values("Interface/" + name + "/" + family)["Addresses"] as? [String] ?? []
            let usable = addresses.filter { !$0.hasPrefix("fe80:") && !$0.hasPrefix("169.254.") }
            guard !usable.isEmpty else { continue }
            let service = global["PrimaryService"] as? String ?? ""
            let dns = values("Service/" + service + "/DNS")["ServerAddresses"] as? [String] ?? []
            fields += [
                dns.filter { $0 != TunnelProfile.tunDNS }.sorted().joined(separator: ","),
                family, name, String(revision.value(name)), global["Router"] as? String ?? "",
                global["PrimaryService"] as? String ?? "", usable.sorted().joined(separator: ","),
            ]
        }
        guard !fields.isEmpty else { return nil }
        return fields.joined(separator: "|")
    }
}
