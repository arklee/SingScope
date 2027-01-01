import Foundation
import Monitor
import Testing

@testable import TunnelDaemon
@testable import TunnelKit

private let wifi = "en0/gateway-a/lease-a"
private let ethernet = "en1/gateway-b/lease-b"

@Test func sleepClockAndSameWiFi() {
    var clock = SleepDetector()
    #expect(clock.sample(continuous: 10, awake: 10) == false)
    #expect(clock.sample(continuous: 100, awake: 100) == false)  // stalled scheduler
    #expect(clock.sample(continuous: 3704, awake: 104) == true)
    #expect(clock.sample(continuous: 3707, awake: 107) == false)

    var plan = Recovery(initialPath: wifi)
    #expect(
        plan.observe(now: 3, path: wifi, wake: false, conflict: nil, hasProbe: false) == .probe(external: false)
    )
    #expect(plan.assess(.local, now: 3, hasProbe: false) == .wait)
    #expect(plan.observe(now: 3704, path: wifi, wake: true, conflict: nil, hasProbe: false) == .wait)
    #expect(
        plan.observe(now: 3707, path: wifi, wake: false, conflict: nil, hasProbe: false)
            == .probe(external: false))
    #expect(plan.assess(.local, now: 3707, hasProbe: false) == .reset)
    plan.resetResult(success: true)
    #expect(plan.assess(.local, now: 3710, hasProbe: false) == .wait)
}

@Test func offlineThenRoamDebounces() {
    var plan = Recovery(initialPath: wifi)
    for t in [3.0, 30, 90, 480] {
        #expect(plan.observe(now: t, path: nil, wake: t == 3, conflict: nil, hasProbe: true) == .wait)
        #expect(plan.assess(.controller, now: t, hasProbe: true) == .wait)
    }
    for (t, net) in [(481.0, wifi), (482, ethernet), (483, wifi), (484, ethernet)] {
        #expect(plan.observe(now: t, path: net, wake: false, conflict: nil, hasProbe: true) == .wait)
    }
    #expect(
        plan.observe(now: 487, path: ethernet, wake: false, conflict: nil, hasProbe: true)
            == .probe(external: true))
    #expect(plan.assess(.online, now: 487, hasProbe: true) == .wait)
    #expect(
        plan.observe(now: 490, path: ethernet, wake: false, conflict: nil, hasProbe: true)
            == .probe(external: false))
}

@Test func guardPreemptsRecoveryEvenWhenOffline() {
    var plan = Recovery(initialPath: wifi)
    #expect(plan.observe(now: 3, path: nil, wake: true, conflict: "Surge", hasProbe: false) == .stop)
    #expect(plan.observe(now: 90, path: wifi, wake: false, conflict: nil, hasProbe: false) == .stop)
    #expect(plan.assess(.exited, now: 120, hasProbe: false) == .wait)
    let own = "default 192.0.2.1 UGScg en0\n0/1 link#32 UScg utun8"
    let lost = TunnelGuard.analyze(surge: false, proxy: false, routes: own, own: "utun8")
    #expect(lost.conflicts.isEmpty && lost.hasDefault && lost.missingRoutes)
    let other = TunnelGuard.analyze(
        surge: false, proxy: false, routes: own + "\n128.0/1 link#25 USc utun6", own: "utun8")
    #expect(!other.conflicts.isEmpty)
    let scoped = TunnelGuard.analyze(surge: false, proxy: false, routes: "default fe80::1 UGcIg utun0")
    #expect(!scoped.hasDefault)
}

@Test func upstreamOutageNeverRestarts() {
    for outage in [Recovery.Health.dns, .upstream] {
        var plan = Recovery(initialPath: wifi)
        for tick in stride(from: 3.0, to: 3600.0, by: 3) {
            let step = plan.observe(now: tick, path: wifi, wake: false, conflict: nil, hasProbe: true)
            let health: Recovery.Health = step == .probe(external: true) ? outage : .local
            #expect(plan.assess(health, now: tick, hasProbe: true) == .wait)
        }
        #expect(
            plan.observe(now: 3700, path: wifi, wake: false, conflict: nil, hasProbe: true)
                == .probe(external: true))
        #expect(plan.assess(.online, now: 3700, hasProbe: true) == .wait)
    }
}

@Test func failureEscalationAndRateLimit() {
    for failure in [Recovery.Health.controller, .routes, .device, .exited] {
        var plan = Recovery(initialPath: wifi)
        #expect(plan.assess(failure, now: 3, hasProbe: false) == .wait)
        #expect(plan.assess(.local, now: 6, hasProbe: false) == .wait)
        #expect(plan.assess(failure, now: 9, hasProbe: false) == .wait)
        #expect(plan.assess(failure, now: 12, hasProbe: false) == .restart)
        plan.restartResult(success: false)
        #expect(plan.assess(.exited, now: 15, hasProbe: false) == .wait)
        #expect(plan.assess(.exited, now: 18, hasProbe: false) == .restart)
        #expect(plan.assess(.exited, now: 21, hasProbe: false) == .wait)
        #expect(plan.assess(.exited, now: 33, hasProbe: false) == .restart)
        #expect(plan.assess(.exited, now: 36, hasProbe: false) == .wait)
        #expect(plan.assess(.exited, now: 300, hasProbe: false) == .wait)
        #expect(plan.assess(.exited, now: 315, hasProbe: false) == .restart)
    }
}

@Test func proxyFailureBoundedPerChange() {
    var plan = Recovery(initialPath: wifi)
    #expect(plan.assess(.proxy, now: 3, hasProbe: true) == .wait)
    #expect(plan.assess(.proxy, now: 6, hasProbe: true) == .reset)
    plan.resetResult(success: true)
    #expect(plan.assess(.proxy, now: 9, hasProbe: true) == .wait)
    #expect(plan.assess(.proxy, now: 12, hasProbe: true) == .restart)
    plan.restartResult(success: true)
    for t in [18.0, 90, 120, 900] {
        #expect(plan.assess(.proxy, now: t, hasProbe: true) == .wait)
    }
    #expect(plan.observe(now: 910, path: ethernet, wake: false, conflict: nil, hasProbe: true) == .wait)
    #expect(plan.assess(.proxy, now: 913, hasProbe: true) == .wait)
    #expect(plan.assess(.proxy, now: 916, hasProbe: true) == .reset)
}

@Test func probeConfigurationIsOptIn() throws {
    #expect(try TunnelProfile.prepare(TunnelProfile.example, secret: "test").probe == nil)
    var root = try #require(JSONSerialization.jsonObject(with: TunnelProfile.example) as? [String: Any])
    for url in [
        "http://example.org", "file:///test", "https://example.org/?token=x", "https://user@example.org/",
    ] {
        root["recovery_url"] = url
        let bytes = try JSONSerialization.data(withJSONObject: root)
        #expect(throws: TunnelError.self) { try TunnelProfile.prepare(bytes, secret: "test") }
    }
    root["recovery_url"] = "https://example.org/probe"
    let plan = try TunnelProfile.prepare(JSONSerialization.data(withJSONObject: root), secret: "test")
    #expect(plan.probe?.final == "direct")
    #expect(!String(decoding: plan.config, as: UTF8.self).contains("example.org"))
    if let bin = ProcessInfo.processInfo.environment["SINGSCOPE_CHECK"] {
        try CoreCheck.validate(plan.config, binary: URL(fileURLWithPath: bin))
    }
}

@Test func physicalLinkSnapshot() throws {
    let link = LinkMonitor()
    #expect(link.uptime >= 0 && link.time >= 0)
    if ProcessInfo.processInfo.environment["SINGSCOPE_CHECK"] != nil,
        try TunnelGuard.inspectNetwork(own: nil).hasDefault
    {
        #expect(link.fingerprint() != nil)
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["SINGSCOPE_MOCK_PORT"] != nil))
func controllerHealthScenarios() async throws {
    let env = ProcessInfo.processInfo.environment
    let port = try #require(UInt16(env["SINGSCOPE_MOCK_PORT"] ?? ""))
    let api = Controller(port: port, secret: "fixture")
    for (endpoint, expected) in [
        ("online", Recovery.Health.online), ("proxy", .proxy),
        ("offline", .upstream), ("dns", .dns),
    ] {
        let raw = Data(
            """
            {"recovery_url":"https://\(endpoint).example/probe","outbounds":[{"type":"direct","tag":"出口 1"}],"route":{"final":"出口 1"}}
            """.utf8)
        let profile = try TunnelProfile.prepare(raw, secret: "secret")
        let probe = try #require(profile.probe)
        #expect(await probe.check(api) == expected)
    }
}

@Test func preserveWorkingFlowsAfterWake() {
    var policy = Recovery(initialPath: wifi)
    #expect(policy.observe(now: 60, path: wifi, wake: true, conflict: nil, hasProbe: false) == .wait)
    #expect(policy.stale)
    #expect(policy.assess(.receiving, now: 64, hasProbe: false) == .wait)
    #expect(!policy.stale)
    #expect(policy.assess(.local, now: 67, hasProbe: false) == .wait)
}
