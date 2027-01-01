import Foundation
import Testing

@testable import TunnelKit

private typealias Object = [String: Any]

@Test func systemProxyOnlyProfile() throws {
    let plan = try TunnelProfile.prepare(
        TunnelProfile.example,
        options: .init(tunEnabled: false, mixedPort: 7890, secret: "test"))
    #expect(!plan.tunEnabled)
    #expect(plan.mixedPort == 7890)
    #expect(!plan.hasExternalUI)
    let root = try #require(JSONSerialization.jsonObject(with: plan.config) as? Object)
    let inbounds = try #require(root["inbounds"] as? [Object])
    #expect(inbounds.count == 1)
    #expect(inbounds[0]["type"] as? String == "mixed")
    #expect(inbounds[0]["listen"] as? String == "127.0.0.1")
    #expect(inbounds[0]["listen_port"] as? Int == 7890)
    let api = try #require((root["experimental"] as? Object)?["clash_api"] as? Object)
    #expect(api["external_controller"] as? String == "127.0.0.1:19092")
    #expect(api["secret"] as? String == "test")
}

@Test func tunAndMixedProfile() throws {
    let raw = Data(
        """
        {
          "inbounds": [
            {"type": "tun", "tag": "user-tun"},
            {"type": "mixed", "tag": "user-mixed", "listen": "127.0.0.1", "listen_port": 10808}
          ],
          "outbounds": [{"type": "direct", "tag": "direct"}],
          "experimental": {"clash_api": {"external_ui": "ui", "secret": "old"}}
        }
        """.utf8)
    let plan = try TunnelProfile.prepare(
        raw, options: .init(tunEnabled: true, mixedPort: 7890, secret: "new"))
    #expect(plan.tunEnabled)
    #expect(plan.mixedPort == 10808)
    #expect(plan.hasExternalUI)
    let root = try #require(JSONSerialization.jsonObject(with: plan.config) as? Object)
    let inbounds = try #require(root["inbounds"] as? [Object])
    #expect(inbounds.count == 2)
    #expect(
        inbounds.contains { $0["type"] as? String == "mixed" && $0["listen_port"] as? Int == 10808 })
    let tun = try #require(inbounds.first { $0["type"] as? String == "tun" })
    #expect(tun["auto_route"] as? Bool == true)
    #expect(tun["dns_mode"] == nil)
    #expect(tun["route_address"] == nil)
    #expect((root["route"] as? Object)?["auto_detect_interface"] as? Bool == true)
    let api = try #require((root["experimental"] as? Object)?["clash_api"] as? Object)
    #expect(api["external_ui"] as? String == "ui")
    #expect(api["secret"] as? String == "new")
}

@Test func rejectOversizedAndNonObject() {
    #expect(throws: TunnelError.self) {
        try TunnelProfile.prepare(
            Data(count: TunnelProfile.limit + 1),
            options: .init(tunEnabled: false, secret: "s"))
    }
    #expect(throws: TunnelError.self) {
        try TunnelProfile.prepare(
            Data("[]".utf8), options: .init(tunEnabled: false, secret: "s"))
    }
}

@Test func parseNetworkServiceOrderAndProxyState() {
    let order = """
        An asterisk (*) denotes that a network service is disabled.
        (1) Thunderbolt Bridge
        (Hardware Port: Thunderbolt Bridge, Device: bridge0)

        (*) Disabled VPN
        (Hardware Port: VPN, Device: en0)

        (2) Wi-Fi
        (Hardware Port: Wi-Fi, Device: en0)
        """
    #expect(SystemProxyManager.serviceName(forDevice: "en0", from: order) == "Wi-Fi")
    #expect(SystemProxyManager.serviceName(forDevice: "bridge0", from: order) == "Thunderbolt Bridge")
    #expect(SystemProxyManager.serviceName(forDevice: "en9", from: order) == nil)

    let enabled = """
        Enabled: Yes
        Server: 127.0.0.1
        Port: 6152
        Authenticated Proxy Enabled: 0
        """
    #expect(
        SystemProxyManager.parseProxyState(enabled)
            == ProxyEndpoint(enabled: true, server: "127.0.0.1", port: 6152))

    let disabled = """
        Enabled: No
        Server:
        Port: 0
        """
    #expect(
        SystemProxyManager.parseProxyState(disabled)
            == ProxyEndpoint(enabled: false, server: "", port: 0))

    #expect(
        SystemProxyManager.parseBypassDomains("There aren't any bypass domains set on Wi-Fi.") == [])
    #expect(
        SystemProxyManager.parseBypassDomains("localhost\n127.0.0.1\n*.local\n")
            == ["localhost", "127.0.0.1", "*.local"])
}

@Test func checkFreePort() throws {
    // Bind an ephemeral port, verify TunnelGuard catches it while bound, then succeeds after release.
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    #expect(fd >= 0)
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = 0
    var len = socklen_t(addr.sin_len)
    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
    }
    #expect(bound == 0)
    listen(fd, 1)
    let gotName = withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
    }
    #expect(gotName == 0)
    let port = UInt16(bigEndian: addr.sin_port)
    #expect(throws: TunnelError.self) {
        try TunnelGuard.checkPort(port, label: "测试")
    }
    close(fd)
    try TunnelGuard.checkPort(port, label: "测试")
}

private final class Echo: NSObject, NSXPCListenerDelegate, TunnelControl {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection conn: NSXPCConnection) -> Bool {
        conn.exportedInterface = NSXPCInterface(with: TunnelControl.self)
        conn.exportedObject = self
        conn.resume()
        return true
    }
    func recentLog(reply: @escaping @Sendable (String, String) -> Void) { reply("sample", "") }
    func diagnostics(reply: @escaping @Sendable (String, String) -> Void) { reply("ok", "") }
    func status(reply: @escaping @Sendable (String, String) -> Void) { reply("mock", "") }
    func start(_ profile: Data, reply: @escaping @Sendable (String, String) -> Void) {
        reply("", profile == TunnelProfile.example ? "blocked" : "malformed")
    }
    func stop(reply: @escaping @Sendable (String, String) -> Void) { reply("", "") }
}

@Test func isolatedXPC() async throws {
    let delegate = Echo()
    let listener = NSXPCListener.anonymous()
    listener.delegate = delegate
    listener.resume()
    defer {
        listener.invalidate()
        withExtendedLifetime(delegate) {}
    }
    func call(_ command: TunnelCommand) async throws -> String {
        try await TunnelClient.request(
            command, on: NSXPCConnection(listenerEndpoint: listener.endpoint))
    }
    #expect(try await call(.status) == "mock")
    do {
        _ = try await call(.start(TunnelProfile.example))
        Issue.record("Unexpected success")
    } catch { #expect(error.localizedDescription == "blocked") }
    #expect(try await call(.stop).isEmpty)
}

@Test func helperStatusEvaluationAndEscaping() throws {
    let digest = "0123456789abcdef0123456789abcdef01234567"
    let daemonPath = "/Library/PrivilegedHelperTools/\(TunnelID.service)/TunnelDaemon"
    let validPlist = try PropertyListSerialization.data(
        fromPropertyList: [
            "ProgramArguments": [daemonPath, "501", digest],
            "EnvironmentVariables": ["SINGSCOPE_HELPER_PROTOCOL": "3"],
        ],
        format: .xml, options: 0)

    #expect(
        HelperInstaller.evaluateStatus(
            plistData: nil, expectedUID: 501, expectedDigest: digest, binariesPresent: false)
            == .notInstalled)
    #expect(
        HelperInstaller.evaluateStatus(
            plistData: validPlist, expectedUID: 501, expectedDigest: digest, binariesPresent: true)
            == .ready)
    #expect(
        HelperInstaller.evaluateStatus(
            plistData: validPlist, expectedUID: 501, expectedDigest: digest.uppercased(),
            binariesPresent: true)
            == .ready)
    #expect(
        HelperInstaller.evaluateStatus(
            plistData: validPlist, expectedUID: 501,
            expectedDigest: "ffffffffffffffffffffffffffffffffffffffff",
            binariesPresent: true) == .outdated)
    #expect(
        HelperInstaller.evaluateStatus(
            plistData: validPlist, expectedUID: 502, expectedDigest: digest, binariesPresent: true)
            == .outdated)
    #expect(
        HelperInstaller.evaluateStatus(
            plistData: validPlist, expectedUID: 501, expectedDigest: digest, binariesPresent: false)
            == .outdated)

    #expect(
        HelperInstaller.shellEscape("/Applications/Sing Scope.app") == "'/Applications/Sing Scope.app'")
    #expect(HelperInstaller.shellEscape("a'b") == "'a'\\''b'")
    #expect(
        HelperInstaller.appleScriptStringLiteral("echo \"hi\" \\ test")
            == "\"echo \\\"hi\\\" \\\\ test\"")
}

@Test func pickFreePortFallsBackWhenBusy() throws {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    #expect(fd >= 0)
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = 0
    var len = socklen_t(addr.sin_len)
    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
    }
    #expect(bound == 0)
    listen(fd, 1)
    _ = withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
    }
    let busyPort = UInt16(bigEndian: addr.sin_port)
    let range: ClosedRange<UInt16> = busyPort...(busyPort &+ 5)
    let picked = try TunnelGuard.pickFreePort(preferred: busyPort, fallbackRange: range)
    #expect(picked != busyPort)
    #expect(range.contains(picked))
}

@Test func dnsSelectionAndInMemoryRewrite() throws {
    #expect(TunnelDNSManager.parseDNSServers("There aren't any DNS Servers set on Wi-Fi.") == [])
    #expect(
        TunnelDNSManager.selectPhysicalDNS(from: ["::1", "fe80::1", "2001:db8::2"]) == "2001:db8::2")
    #expect(TunnelDNSManager.parseDNSServers("172.29.255.2\n") == ["172.29.255.2"])
    #expect(
        TunnelDNSManager.selectPhysicalDNS(from: [
            "198.18.0.2", "172.29.255.2", "127.0.0.1", "fe80::1", "192.168.0.1", "1.1.1.1",
        ]) == "192.168.0.1")
    #expect(TunnelDNSManager.selectPhysicalDNS(from: ["198.18.0.2", "fe80::1"]) == nil)
    #expect(
        TunnelDNSManager.sanitizeOriginalDNS(["198.18.0.2", "172.29.255.2", "127.0.0.1"]) == [])
    #expect(
        TunnelDNSManager.sanitizeOriginalDNS(["198.18.0.2", "223.5.5.5", "fe80::1"])
            == ["223.5.5.5", "fe80::1"])

    let raw = Data(
        """
        {
          "dns": {
            "servers": [
              {"type": "local", "tag": "system"},
              {"type": "https", "tag": "remote", "server": "1.1.1.1", "path": "/dns-query"}
            ],
            "final": "remote"
          },
          "outbounds": [{"type": "direct", "tag": "direct"}],
          "route": {"default_domain_resolver": "system", "rules": [], "final": "direct"}
        }
        """.utf8)
    let prepared = try TunnelProfile.prepare(
        raw,
        options: .init(
            tunEnabled: true,
            controllerPort: 19095,
            secret: "s",
            localDNSFallback: "192.168.0.1"))
    #expect(prepared.hasDNS)
    #expect(prepared.controllerPort == 19095)
    let doc = try #require(JSONSerialization.jsonObject(with: prepared.config) as? Object)
    let dns = try #require(doc["dns"] as? Object)
    let servers = try #require(dns["servers"] as? [Object])
    #expect(servers[0]["type"] as? String == "udp")
    #expect(servers[0]["tag"] as? String == "system")
    #expect(servers[0]["server"] as? String == "192.168.0.1")
    #expect(servers[1]["type"] as? String == "https")
    let rules = try #require((doc["route"] as? Object)?["rules"] as? [Object])
    #expect(rules.first?["action"] as? String == "hijack-dns")
    let api = try #require((doc["experimental"] as? Object)?["clash_api"] as? Object)
    #expect(api["external_controller"] as? String == "127.0.0.1:19095")
    #expect(api["access_control_allow_origin"] == nil)
    #expect(api["access_control_allow_private_network"] == nil)
    if let bin = ProcessInfo.processInfo.environment["SINGSCOPE_CHECK"] {
        try CoreCheck.validate(prepared.config, binary: URL(fileURLWithPath: bin))
    }
}

@Test func webUIManagerSelectionAndRemoval() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fm = FileManager.default
    let zashDir = dir.appending(path: "ui/zashboard")
    let yacdDir = dir.appending(path: "ui/yacd")
    try fm.createDirectory(at: zashDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: yacdDir, withIntermediateDirectories: true)
    try Data("<html></html>".utf8).write(to: zashDir.appending(path: "index.html"))
    try Data("<html></html>".utf8).write(to: yacdDir.appending(path: "index.html"))

    let manager = WebUIManager(baseDirectory: dir)
    #expect(await manager.installedDashboards() == [.zashboard, .yacd])
    try await manager.select(.yacd)
    #expect(await manager.selectedDashboard() == .yacd)
    #expect(WebUIManager.activeRelativePath(in: dir) == "ui/yacd")

    try await manager.remove(.yacd)
    #expect(await manager.installedDashboards() == [.zashboard])
    #expect(await manager.selectedDashboard() == .zashboard)
    #expect(WebUIManager.activeRelativePath(in: dir) == "ui/zashboard")

    try await manager.remove(.zashboard)
    #expect(await manager.installedDashboards().isEmpty)
    #expect(WebUIManager.activeRelativePath(in: dir) == nil)
}
