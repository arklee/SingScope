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
    #expect(tun["dns_mode"] as? String == "disabled")
    #expect((root["route"] as? Object)?["auto_detect_interface"] as? Bool == true)
    let api = (root["experimental"] as? Object)?["clash_api"] as? Object
    #expect(api?["external_controller"] as? String == "127.0.0.1:19092")
    #expect(api?["secret"] as? String == "test")
}

@Test func unsafeInputRejected() throws {
    let base = try #require(JSONSerialization.jsonObject(with: TunnelProfile.example) as? Object)
    for extra: Object in [
        ["inbounds": []], ["experimental": [:]], ["log": ["output": "/tmp/log"]], ["services": []],
        ["route": ["final": "direct", "rule_set": []]],
        ["route": ["final": "direct", "rules": [["action": "hijack-dns"]]]],
        ["outbounds": [["type": "shadowsocks", "tag": "direct", "plugin": "x"]]],
        ["outbounds": [["type": "trojan", "tag": "direct", "tls": ["certificate_path": "/etc/file"]]]],
        ["outbounds": [["type": "direct", "tag": "direct", "server": ["path": "x"]]]],
        ["outbounds": [["type": "direct", "tag": "direct", "TLS": [:]]]],
    ] {
        let data = try JSONSerialization.data(withJSONObject: base.merging(extra) { _, new in new })
        #expect(throws: TunnelError.self) { try TunnelProfile.render(data, secret: "secret") }
    }
    #expect(throws: TunnelError.self) {
        try TunnelProfile.render(Data(count: TunnelProfile.limit + 1), secret: "secret")
    }
}

@Test func surgeAndRoutes() {
    let clean = "default 192.0.2.1 UGScg en0\ndefault fe80::1 UGcIg utun0"
    let conflict = clean + "\n0/1 link#25 UScg utun6\n128.0/1 link#25 USc utun6"
    #expect(TunnelGuard.blockers(surge: false, proxy: false, routes: clean).isEmpty)
    #expect(TunnelGuard.blockers(surge: true, proxy: false, routes: clean).count == 1)
    #expect(TunnelGuard.blockers(surge: true, proxy: true, routes: conflict).count == 3)
    #expect(!TunnelGuard.blockers(surge: false, proxy: false, routes: conflict, own: "utun6").isEmpty)
    let both = conflict + "\n::/1 link#25 USc utun6\n8000::/1 link#25 USc utun6"
    #expect(TunnelGuard.blockers(surge: false, proxy: false, routes: both, own: "utun6").isEmpty)
    #expect(
        !TunnelGuard.blockers(
            surge: false, proxy: false, routes: both + "\n64/2 link#55 USc utun7", own: "utun6"
        ).isEmpty)
    #expect(TunnelGuard.blockers(surge: false, proxy: false, routes: "8000::/1 link#10 USc utun2").count == 1)
}

private final class Echo: NSObject, NSXPCListenerDelegate, TunnelControl {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection conn: NSXPCConnection) -> Bool {
        conn.exportedInterface = NSXPCInterface(with: TunnelControl.self)
        conn.exportedObject = self
        conn.resume()
        return true
    }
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
        try await TunnelClient.request(command, on: NSXPCConnection(listenerEndpoint: listener.endpoint))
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
    let bin = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["SINGSCOPE_CHECK"]))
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
        try await TunnelClient.request(command, on: NSXPCConnection(listenerEndpoint: listener.endpoint))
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
