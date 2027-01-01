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
        #expect(plan.assess(.exited, now: 300) == .wait)
        #expect(plan.assess(.exited, now: 315) == .restart)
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
