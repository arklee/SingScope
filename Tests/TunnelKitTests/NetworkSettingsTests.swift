import Foundation
import Testing

@testable import TunnelKit

/// Synchronous command simulator. No test invokes a live networksetup command.
private final class FakeNetwork: @unchecked Sendable {
    var service = "Wi-Fi"
    var proxies: [String: ProxyEndpoint] = [:]
    var dns: [String: [String]] = [:]
    var bypass: [String: [String]] = [:]
    var writes = 0
    var fail: String?
    var ignoreDNS = false
    var settings: NetworkSettings {
        NetworkSettings(run: { try self.run($0) }, primary: { self.service }, flush: {})
    }

    func run(_ args: [String]) throws -> String {
        let command = args[0]
        let service = args[1]
        if command == fail { throw TunnelError("mock failure") }
        if command.hasPrefix("-set") { writes += 1 }
        switch command {
        case "-getdnsservers":
            return dns[service]?.joined(separator: "\n").nonEmpty
                ?? "There aren't any DNS Servers set on Wi-Fi."
        case "-setdnsservers":
            if !ignoreDNS { dns[service] = args[2] == "Empty" ? [] : Array(args.dropFirst(2)) }
        case "-getproxybypassdomains": return (bypass[service] ?? []).joined(separator: "\n")
        case "-setproxybypassdomains":
            bypass[service] = args[2] == "Empty" ? [] : Array(args.dropFirst(2))
        default:
            let key = service + "/" + command.dropFirst(4).replacingOccurrences(of: "state", with: "")
            let prior = proxies[key] ?? .init(enabled: false, server: "", port: 0)
            if command.hasPrefix("-get") {
                return
                    "Enabled: \(prior.enabled ? "Yes" : "No")\nServer: \(prior.server)\nPort: \(prior.port)\n"
            } else if command.hasSuffix("state") {
                proxies[key] = .init(enabled: args[2] == "on", server: prior.server, port: prior.port)
            } else {
                proxies[key] = .init(enabled: true, server: args[2], port: UInt16(args[3])!)
            }
        }
        return ""
    }
}

extension String {
    fileprivate var nonEmpty: String? { isEmpty ? nil : self }
}

@Test func noProxyOwnershipNeverDisablesAnotherApp() async throws {
    let fake = FakeNetwork()
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let manager = SystemProxyManager(backupURL: dir.appending(path: "proxy"), network: fake.settings)
    let foreign = ProxyEndpoint(enabled: true, server: "127.0.0.1", port: 9999)
    fake.proxies["Wi-Fi/webproxy"] = foreign
    try await manager.disable()
    #expect(fake.writes == 0)
    _ = try await manager.enable(port: 9876)
    fake.proxies["Wi-Fi/securewebproxy"] = foreign
    fake.bypass["Wi-Fi"] = ["custom.local"]
    #expect(try await manager.reconcile(port: 9876) == nil)
    #expect(fake.bypass["Wi-Fi"] == ["custom.local"])
    #expect(fake.proxies["Wi-Fi/securewebproxy"] == foreign)
    #expect(fake.proxies["Wi-Fi/webproxy"] == foreign)
    #expect(fake.proxies["Wi-Fi/socksfirewallproxy"]?.enabled == false)
}

@Test func migrationAndFailedRestoreSurviveRelaunch() async throws {
    let fake = FakeNetwork()
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "proxy")
    let manager = SystemProxyManager(backupURL: file, network: fake.settings)
    fake.bypass["Wi-Fi"] = ["internal.example"]
    _ = try await manager.enable(port: 8899)
    let writes = fake.writes
    #expect(try await manager.reconcile(port: 8899) == "Wi-Fi")
    #expect(fake.writes == writes)
    fake.service = "USB"
    #expect(try await manager.reconcile(port: 8899) == "USB")
    #expect(fake.bypass["Wi-Fi"] == ["internal.example"])
    #expect(fake.proxies["Wi-Fi/webproxy"]?.enabled == false)
    #expect(fake.proxies["USB/webproxy"]?.port == 8899)
    fake.fail = "-setwebproxystate"
    await #expect(throws: TunnelError.self) { try await manager.disable() }
    #expect(FileManager.default.fileExists(atPath: file.path))
    fake.fail = nil
    try await SystemProxyManager(backupURL: file, network: fake.settings).disable()
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(fake.proxies["USB/webproxy"]?.enabled == false)
}

@Test func partialEnableRollsBackAndCorruptBackupBlocksMutation() async throws {
    let fake = FakeNetwork()
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "proxy")
    let manager = SystemProxyManager(backupURL: file, network: fake.settings)
    fake.fail = "-setsecurewebproxy"
    await #expect(throws: TunnelError.self) { try await manager.enable(port: 7890) }
    #expect(fake.proxies["Wi-Fi/webproxy"]?.enabled == false)
    try Data("{".utf8).write(to: file)
    let writes = fake.writes
    await #expect(throws: TunnelError.self) { try await manager.enable(port: 7890) }
    #expect(fake.writes == writes)
}

@Test func dnsRollbackRetainsBackupAndRespectsExternalChanges() async throws {
    let fake = FakeNetwork()
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "dns")
    let dns = TunnelDNSManager(backupURL: file, network: fake.settings)
    let original = ["192.0.2.1", "2001:db8::1"]
    fake.dns["Wi-Fi"] = original
    try await dns.enable()
    #expect(fake.dns["Wi-Fi"] == [TunnelProfile.tunDNS])
    fake.ignoreDNS = true
    await #expect(throws: TunnelError.self) { try await dns.restore() }
    #expect(FileManager.default.fileExists(atPath: file.path))
    fake.ignoreDNS = false
    fake.service = "USB"
    try await TunnelDNSManager(backupURL: file, network: fake.settings).enable()
    #expect(fake.dns["Wi-Fi"] == original)
    #expect(fake.dns["USB"] == [TunnelProfile.tunDNS])
    fake.dns["USB"] = ["192.0.2.4"]
    await #expect(throws: TunnelError.self) { try await dns.enable() }
    try await dns.restore()
    #expect(fake.dns["USB"] == ["192.0.2.4"])
    #expect(!FileManager.default.fileExists(atPath: file.path))
    fake.fail = "-getdnsservers"
    let writes = fake.writes
    await #expect(throws: TunnelError.self) { try await dns.enable() }
    #expect(fake.writes == writes)
}

@Test func originalDisabledProxyReenabledByUserIsPreserved() async throws {
    let fake = FakeNetwork()
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "proxy")
    let manager = SystemProxyManager(backupURL: file, network: fake.settings)
    fake.proxies["Wi-Fi/webproxy"] = .init(enabled: false, server: "127.0.0.1", port: 9876)
    _ = try await manager.enable(port: 7890)
    fake.proxies["Wi-Fi/webproxy"] = .init(enabled: true, server: "127.0.0.1", port: 9876)
    try await manager.disable()
    #expect(fake.proxies["Wi-Fi/webproxy"]?.enabled == true)
}

@Test func dnsAutomaticAndManualRestore() async throws {
    let fake = FakeNetwork()
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "dns")
    let manager = TunnelDNSManager(backupURL: file, network: fake.settings)
    for source in [[], ["127.0.0.1"], ["192.0.2.10", "2001:db8::5"]] {
        fake.dns["Wi-Fi"] = source
        try await manager.enable()
        let written = fake.writes
        try await manager.enable()
        #expect(fake.writes == written)
        try await manager.restore()
        #expect(fake.dns["Wi-Fi"] == source)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}

@Test func retryTransientFailureAfterReturningOldService() async throws {
    let fake = FakeNetwork()
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let manager = SystemProxyManager(backupURL: dir.appending(path: "proxy"), network: fake.settings)
    _ = try await manager.enable(port: 7890)
    fake.service = "USB"
    fake.fail = "-setsecurewebproxy"
    await #expect(throws: TunnelError.self) { try await manager.reconcile(port: 7890) }
    #expect(fake.proxies["Wi-Fi/webproxy"]?.enabled == false)
    fake.fail = nil
    #expect(try await manager.reconcile(port: 7890) == "USB")
    try await manager.disable()
    #expect(try await manager.reconcile(port: 7890) == nil)
}
