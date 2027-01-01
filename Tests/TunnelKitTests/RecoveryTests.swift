import Foundation
import Monitor
import Testing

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
        plan.observe(now: 3, path: wifi, wake: false, conflict: nil) == .probe
    )
    #expect(plan.assess(.local, now: 3) == .wait)
    #expect(plan.observe(now: 3704, path: wifi, wake: true, conflict: nil) == .wait)
    #expect(
        plan.observe(now: 3707, path: wifi, wake: false, conflict: nil)
            == .probe)
    #expect(plan.assess(.local, now: 3707) == .reset)
    plan.resetResult(success: true)
    #expect(plan.assess(.local, now: 3710) == .wait)
}

@Test func offlineThenRoamDebounces() {
    var plan = Recovery(initialPath: wifi)
    for t in [3.0, 30, 90, 480] {
        #expect(plan.observe(now: t, path: nil, wake: t == 3, conflict: nil) == .wait)
        #expect(plan.assess(.controller, now: t) == .wait)
    }
    for (t, net) in [(481.0, wifi), (482, ethernet), (483, wifi), (484, ethernet)] {
        #expect(plan.observe(now: t, path: net, wake: false, conflict: nil) == .wait)
    }
    #expect(
        plan.observe(now: 487, path: ethernet, wake: false, conflict: nil)
            == .probe)
    #expect(plan.assess(.receiving, now: 487) == .wait)
    #expect(
        plan.observe(now: 490, path: ethernet, wake: false, conflict: nil)
            == .probe)
}

@Test func guardPreemptsRecoveryEvenWhenOffline() {
    var plan = Recovery(initialPath: wifi)
    #expect(plan.observe(now: 3, path: nil, wake: true, conflict: "路由冲突") == .stop)
    #expect(plan.observe(now: 90, path: wifi, wake: false, conflict: nil) == .stop)
    #expect(plan.assess(.exited, now: 120) == .wait)
    let own = "default 192.0.2.1 UGScg en0\n64/2 link#32 UScg utun8"
    let lost = TunnelGuard.analyze(routes: own, own: "utun8")
    #expect(lost.conflicts.isEmpty && lost.hasDefault && lost.missingRoutes)
    let other = TunnelGuard.analyze(
        routes: own + "\n128.0/1 link#25 USc utun6", own: "utun8")
    #expect(!other.conflicts.isEmpty)
    let scoped = TunnelGuard.analyze(routes: "default fe80::1 UGcIg utun0")
    #expect(!scoped.hasDefault)
}

@Test func failureEscalationAndRateLimit() {
    for failure in [Recovery.Health.controller, .routes, .device, .exited] {
        var plan = Recovery(initialPath: wifi)
        #expect(plan.assess(failure, now: 3) == .wait)
        #expect(plan.assess(.local, now: 6) == .wait)
        #expect(plan.assess(failure, now: 9) == .wait)
        #expect(plan.assess(failure, now: 12) == .restart)
        plan.restartResult(success: false)
        #expect(plan.assess(.exited, now: 15) == .wait)
        #expect(plan.assess(.exited, now: 18) == .restart)
        #expect(plan.assess(.exited, now: 21) == .wait)
        #expect(plan.assess(.exited, now: 33) == .restart)
        #expect(plan.assess(.exited, now: 36) == .wait)
        #expect(plan.assess(.exited, now: 300) == .stop)
        #expect(plan.observe(now: 315, path: wifi, wake: true, conflict: nil) == .stop)
    }
}

@Test func loginChangeRequiresTwoRealSamples() {
    var login = LoginCheck()
    for id: uid_t in [501, 0, 0, 502, 0, 502, 501, 502] {
        #expect(login.switched(owner: 501, current: id) == false)
    }
    #expect(login.switched(owner: 501, current: 502) == true)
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

@Test func preserveWorkingFlowsAfterWake() {
    var policy = Recovery(initialPath: wifi)
    #expect(policy.observe(now: 60, path: wifi, wake: true, conflict: nil) == .wait)
    #expect(policy.stale)
    #expect(policy.assess(.receiving, now: 64) == .wait)
    #expect(!policy.stale)
    #expect(policy.assess(.local, now: 67) == .wait)
}

@Test func physicalRoutesDetermineRequiredFamilies() {
    let base = "default 192.0.2.1 UGScg en0\ndefault fe80::1 UGcIg utun0\n10/8 link#12 USc utun7"
    #expect(TunnelGuard.analyze(routes: base).conflicts.isEmpty)
    func rows(_ prefixes: [String]) -> String {
        prefixes.map { "\n\($0) link#25 USc utun6" }.joined()
    }
    let v4 = ["1", "2/7", "4/6", "8/5", "16/4", "32/3", "64/2", "128.0/1"]
    let v6 = [
        "100::/8", "200::/7", "400::/6", "800::/5", "1000::/4", "2000::/3", "4000::/2", "8000::/1",
    ]
    let ipv4 = base + rows(v4)
    #expect(!TunnelGuard.analyze(routes: ipv4).conflicts.isEmpty)
    #expect(!TunnelGuard.analyze(routes: ipv4, own: "utun6").missingRoutes)
    let dual = ipv4 + "\ndefault fe80::1%en0 UGcg en0"
    #expect(TunnelGuard.analyze(routes: dual, own: "utun6").missingRoutes)
    let both = dual + rows(v6)
    #expect(!TunnelGuard.analyze(routes: both, own: "utun6").missingRoutes)
    #expect(
        !TunnelGuard.analyze(routes: both + "\n::/1 link#3 USc utun7", own: "utun6").conflicts.isEmpty)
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

@Test func dnsChangeRequiresTwoSamplesAndDoesNotConsumeOfflineRetries() throws {
    var plan = Recovery(initialPath: wifi)
    #expect(plan.assess(.dns, now: 1) == .wait)
    #expect(plan.observe(now: 2, path: nil, wake: false, conflict: nil) == .wait)
    #expect(plan.assess(.dns, now: 3600) == .wait)
    #expect(plan.observe(now: 3601, path: ethernet, wake: false, conflict: nil) == .wait)
    #expect(plan.observe(now: 3604, path: ethernet, wake: false, conflict: nil) == .probe)
    #expect(plan.assess(.dns, now: 3604) == .wait)
    #expect(plan.assess(.dns, now: 3607) == .restart)
    plan.restartResult(success: true)
    #expect(plan.assess(.local, now: 3610) == .wait)

    let raw = Data(
        #"{"dns":{"servers":[{"type":"local","tag":"resolver"}]},"route":{"final":"edge"}}"#.utf8)
    for address in ["192.0.2.1", "192.0.2.2"] {
        let result = try TunnelProfile.prepare(
            raw, options: .init(tunEnabled: true, secret: "test", localDNSFallback: address))
        #expect(result.usesPhysicalDNS)
        #expect(String(decoding: result.config, as: UTF8.self).contains(address))
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["SINGSCOPE_CHECK"] != nil))
func loopbackCoreRecoveryUsesSessionAndRespectsStop() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let binary = URL(
        fileURLWithPath: try #require(ProcessInfo.processInfo.environment["SINGSCOPE_CHECK"]))
    let core = LocalCore(binary: binary, directory: dir)
    let port = try TunnelGuard.pickFreePort(preferred: 31961, fallbackRange: 31962...32002)
    do {
        let session = try await core.start(raw: TunnelProfile.example, mixedPort: port)
        let api = Controller(port: session.controllerPort, secret: session.secret)
        #expect(await api.alive())
        try Data("{bad edit".utf8).write(to: dir.appending(path: "config.json"))
        try await core.recover()
        #expect(await api.alive())
        #expect(await core.activeMixedPort == port)
        let recovery = Task { try await core.recover() }
        await core.stop()
        _ = await recovery.result
        #expect(await core.isRunning == false)
        #expect(await core.hasSession == false)
        await #expect(throws: CancellationError.self) { try await core.recover() }
        #expect(await api.alive() == false)
    } catch {
        await core.stop()
        throw error
    }
}

private final class SimulatedLink: LinkSource, @unchecked Sendable {
    var path: String? = wifi
    var time = 0.0
    var uptime = 0.0
    var generation = 0
    func fingerprint() -> String? { path }
}

@Test func discardResultsWhenSleepOrRoamingInterruptsProbe() {
    let source = SimulatedLink()
    var watch = NetworkWatch(link: source)
    #expect(watch.observe() == .probe)
    #expect(watch.checkSettings)
    source.time = 1800
    #expect(watch.stillCurrent() == false)
    #expect(watch.observe() == .wait)
    source.time += 3
    source.uptime += 3
    #expect(watch.observe() == .probe && watch.policy.stale)
    source.path = ethernet
    #expect(watch.stillCurrent() == false)
    #expect(watch.observe() == .wait)
    source.time += 3
    source.uptime += 3
    #expect(watch.observe() == .probe && watch.checkSettings)
    #expect(watch.stillCurrent() == true)
    #expect(watch.policy.assess(.receiving, now: source.time) == .wait)
    #expect(watch.observe() == .probe && !watch.checkSettings)
    source.generation += 1
    #expect(watch.observe() == .probe && watch.checkSettings)
    source.path = nil
    #expect(watch.stillCurrent() == false)
    #expect(watch.observe() == .wait)
}

@Test func roamingPreservesNewFlowsAndUploads() throws {
    func sample(_ id: String, _ uploaded: Int) throws -> Snapshot {
        let json = """
            {"downloadTotal":0,"uploadTotal":\(uploaded),"connections":[{"id":"\(id)","metadata":{},"download":0,"upload":\(uploaded)}]}
            """
        return try JSONDecoder().decode(Snapshot.self, from: Data(json.utf8))
    }
    let before = try sample("same", 1)
    #expect(Controller.activity(before: before, after: before) == .local)
    #expect(try Controller.activity(before: before, after: sample("same", 4)) == .receiving)
    #expect(try Controller.activity(before: before, after: sample("new", 1)) == .idle)
}

@Test func ipv6OnlyDoesNotRequireIPv4SplitRoutes() {
    let prefixes = [
        "100::/8", "200::/7", "400::/6", "800::/5", "1000::/4", "2000::/3", "4000::/2", "8000::/1",
    ]
    let text =
        "default fe80::1%en0 UGcg en0\n"
        + prefixes.map { "\($0) link#25 USc utun4" }.joined(separator: "\n")
    let result = TunnelGuard.analyze(routes: text, own: "utun4")
    #expect(result.hasDefault && !result.missingRoutes && result.conflicts.isEmpty)
}

@Test func oldHelperRequiresProtocolUpdateEvenWithStableSignature() throws {
    let digest = "leaf-" + String(repeating: "a", count: 40)
    let legacy = try PropertyListSerialization.data(
        fromPropertyList: [
            "ProgramArguments": [
                "/Library/PrivilegedHelperTools/\(TunnelID.service)/TunnelDaemon", "501", digest,
            ]
        ], format: .xml, options: 0)
    #expect(
        HelperInstaller.evaluateStatus(
            plistData: legacy, expectedUID: 501, expectedDigest: digest, binariesPresent: true)
            == .outdated)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["SINGSCOPE_AUDIT_DEVICE"] != nil))
func readOnlyLiveTunnelRoutes() throws {
    let device = try #require(ProcessInfo.processInfo.environment["SINGSCOPE_AUDIT_DEVICE"])
    let inspection = try TunnelGuard.inspectNetwork(own: device)
    #expect(inspection.hasDefault && !inspection.missingRoutes && inspection.conflicts.isEmpty)
    #expect(LinkMonitor().fingerprint() != nil)
    #expect(try !NetworkSettings.live.primary().isEmpty)
}
