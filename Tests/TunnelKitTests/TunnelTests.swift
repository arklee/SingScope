import Foundation
import Testing

@testable import TunnelDaemon
@testable import TunnelKit

private typealias Object = [String: Any]

@Test func boundedProfile() throws {
    let data = try TunnelProfile.render(TunnelProfile.example, secret: "test")
    let root = try #require(JSONSerialization.jsonObject(with: data) as? Object)
    let tun = try #require((root["inbounds"] as? [Object])?.first)
    #expect(tun["type"] as? String == "tun")
    #expect(tun["auto_route"] as? Bool == true)
    #expect(tun["route_address"] == nil)
    #expect(tun["dns_mode"] as? String == "disabled")
    #expect((root["route"] as? Object)?["auto_detect_interface"] as? Bool == true)
    let api = (root["experimental"] as? Object)?["clash_api"] as? Object
    #expect(api?["external_controller"] as? String == "127.0.0.1:19092")
    #expect(api?["secret"] as? String == "test")
}

@Test func managedFieldsAndBoundedInput() throws {
    let raw = Data(
        """
        {"inbounds":[{"type":"http","listen":"0.0.0.0","listen_port":9000}],
         "outbounds":[{"type":"direct","tag":"direct"}],
         "experimental":{"clash_api":{"secret":"external","external_controller":"0.0.0.0:9090"}}}
        """.utf8)
    let plan = try TunnelProfile.prepare(raw, secret: "session")
    do {
        let bytes = plan.config
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(!text.contains("0.0.0.0:9090") && !text.contains("9000"))
        #expect(!text.contains(#""secret":"external""#))
    }
    #expect(throws: TunnelError.self) {
        try TunnelProfile.render(Data(count: TunnelProfile.limit + 1), secret: "secret")
    }
}

@Test func physicalRoutesDetermineRequiredFamilies() {
    let base = "default 192.0.2.1 UGScg en0\ndefault fe80::1 UGcIg utun0\n10/8 link#12 USc utun7"
    #expect(TunnelGuard.analyze(routes: base).conflicts.isEmpty)
    func rows(_ prefixes: [String]) -> String {
        prefixes.map { "\n\($0) link#25 USc utun6" }.joined()
    }
    let v4 = ["1", "2/7", "4/6", "8/5", "16/4", "32/3", "64/2", "128.0/1"]
    let v6 = ["100::/8", "200::/7", "400::/6", "800::/5", "1000::/4", "2000::/3", "4000::/2", "8000::/1"]
    let ipv4 = base + rows(v4)
    #expect(!TunnelGuard.analyze(routes: ipv4).conflicts.isEmpty)
    #expect(!TunnelGuard.analyze(routes: ipv4, own: "utun6").missingRoutes)
    let dual = ipv4 + "\ndefault fe80::1%en0 UGcg en0"
    #expect(TunnelGuard.analyze(routes: dual, own: "utun6").missingRoutes)
    let both = dual + rows(v6)
    #expect(!TunnelGuard.analyze(routes: both, own: "utun6").missingRoutes)
    #expect(!TunnelGuard.analyze(routes: both + "\n::/1 link#3 USc utun7", own: "utun6").conflicts.isEmpty)
    for prefix in v4 + v6 {
        let incomplete = both.replacingOccurrences(of: rows([prefix]), with: "")
        #expect(TunnelGuard.analyze(routes: incomplete, own: "utun6").missingRoutes)
    }
    let full =
        base
        + rows([
            "1.0.0.0/8", "2.0.0.0/7", "4.0.0.0/6", "8.0.0.0/5",
            "16.0.0.0/4", "32.0.0.0/3", "64.0.0.0/2", "128.0.0.0/1",
        ])
    #expect(!TunnelGuard.analyze(routes: full, own: "utun6").missingRoutes)
}

@Test func zeroBasedSplitIsNotAHealthyDarwinTunnel() {
    let old =
        "default 192.0.2.1 UGScg en0\n0/1 link#25 UScg utun6\n128.0/1 link#25 USc utun6\n::/1 link#25 USc utun6\n8000::/1 link#25 USc utun6"
    #expect(!TunnelGuard.analyze(routes: old).conflicts.isEmpty)
    #expect(TunnelGuard.analyze(routes: old, own: "utun6").missingRoutes)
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

@Test(.enabled(if: ProcessInfo.processInfo.environment["SINGSCOPE_CHECK"] != nil))
func offlinePreflight() throws {
    let bin = URL(
        fileURLWithPath: try #require(ProcessInfo.processInfo.environment["SINGSCOPE_CHECK"]))
    let sample = Data(
        """
        {"outbounds":[{"type":"socks","tag":"edge","server":"192.0.2.10","server_port":1080},
        {"type":"direct","tag":"direct"}],
        "route":{"final":"edge","rules":[{"ip_is_private":true,"outbound":"direct"}]}}
        """.utf8)
    for input in [TunnelProfile.example, sample] {
        let data = try TunnelProfile.render(input, secret: "check-only")
        try CoreCheck.validate(data, binary: bin)
    }
    print("Read-only preflight:", try TunnelGuard.inspect())
}

// Exercise the actual service in the current login session, without a system job.
// The request is deliberately empty and cannot produce a runnable TUN config.
@Test(.enabled(if: ProcessInfo.processInfo.environment["SINGSCOPE_CHECK"] != nil))
func daemonRefusesStart() async throws {
    try #require(geteuid() != 0)
    let delegate = Listener(owner: getuid())
    let listener = NSXPCListener.anonymous()
    listener.delegate = delegate
    listener.resume()
    defer {
        listener.invalidate()
        withExtendedLifetime(delegate) {}
    }
    func request(_ command: TunnelCommand) async throws -> String {
        try await TunnelClient.request(
            command, on: NSXPCConnection(listenerEndpoint: listener.endpoint))
    }
    #expect(try await request(.status).isEmpty)
    #expect(try await request(.diagnostics) == "未启动")
    let reasons = try TunnelGuard.inspect()
    do {
        _ = try await request(.start(Data()))
        Issue.record("Invalid profile reached TUN")
    } catch {
        let expected = reasons.isEmpty ? "服务需要系统权限。" : reasons.joined(separator: "；")
        #expect(error.localizedDescription == expected)
    }
    #expect(try await request(.stop).isEmpty)
    #expect(try await request(.diagnostics) == "TUN 已停止")
    #expect(try await request(.status).isEmpty)
}

@Test func vlessPolicy() throws {
    let input = Data(
        """
        {"outbounds":[{"tag":"edge","type":"vless","server":"127.0.0.1","server_port":443,
          "uuid":"b958ee50-60e7-4f64-8231-edd63c9dc22d","flow":"xtls-rprx-vision",
          "tls":{"enabled":true,"server_name":"test.invalid"}},{"tag":"direct","type":"direct"}],
         "route":{"final":"edge","rules":[{"protocol":["quic"],"action":"reject"}]}}
        """.utf8)
    let plan = try TunnelProfile.prepare(input, secret: "test")
    #expect(plan.kind == "vless" && plan.final == "edge" && plan.ruleCount == 1)
    if let binary = ProcessInfo.processInfo.environment["SINGSCOPE_CHECK"] {
        try CoreCheck.validate(plan.config, binary: URL(fileURLWithPath: binary))
    }
    let duplicate = Data(
        #"{"outbounds":[{"tag":"x","type":"direct"},{"tag":"x","type":"direct"}],"route":{"final":"x"}}"#
            .utf8)
    if let binary = ProcessInfo.processInfo.environment["SINGSCOPE_CHECK"] {
        let config = try TunnelProfile.prepare(duplicate, secret: "test").config
        #expect(throws: TunnelError.self) {
            try CoreCheck.validate(config, binary: URL(fileURLWithPath: binary))
        }
    }
}

// scripts/test-vision.py supplies a temporary TLS peer and HTTP endpoint.
// Trust the self-signed certificate only for this synthetic loopback fixture.
@Test(.enabled(if: ProcessInfo.processInfo.environment["SINGSCOPE_VISION_PORTS"] != nil))
func visionLoopback() throws {
    let env = ProcessInfo.processInfo.environment
    let ports = try #require(
        env["SINGSCOPE_VISION_PORTS"]?.split(separator: ",").compactMap { UInt16($0) })
    try #require(ports.count == 3)
    let input = Data(
        """
        {"outbounds":[{"tag":"edge","type":"vless","server":"127.0.0.1","server_port":\(ports[0]),
          "uuid":"\(try #require(env["SINGSCOPE_VISION_ID"]))","flow":"xtls-rprx-vision",
          "tls":{"enabled":true,"server_name":"test.invalid","insecure":true}}],
         "route":{"final":"edge"}}
        """.utf8)
    var fixture = try #require(JSONSerialization.jsonObject(with: input) as? Object)
    fixture["inbounds"] = [["type": "mixed", "listen": "127.0.0.1", "listen_port": Int(ports[1])] as Object]
    let local = try JSONSerialization.data(withJSONObject: fixture)
    let core = Process()
    core.executableURL = URL(fileURLWithPath: try #require(env["SINGBOX_BIN"]))
    core.arguments = ["run", "-c", "stdin"]
    try CoreCheck.feed(local, to: core)
    defer {
        if core.isRunning { core.terminate() }
        core.waitUntilExit()
    }
    for scheme in ["socks5h", "http"] {
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.environment = [:]
        curl.arguments = [
            "-q", "--silent", "--fail", "--retry-connrefused", "--retry", "2",
            "--max-time", "4", "--proxy", "\(scheme)://127.0.0.1:\(ports[1])",
            "http://127.0.0.1:\(ports[2])/test",
        ]
        let pipe = Pipe()
        curl.standardOutput = pipe
        try curl.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        curl.waitUntilExit()
        #expect(core.isRunning && curl.terminationStatus == 0)
        #expect(data == Data("vision-ok".utf8))
    }
}
