import Foundation
import Monitor

/// All deadlines use time that includes sleep, never wall-clock time.
package struct Recovery: Sendable {
    package enum Health: String, Sendable {
        case local = "网卡、路由和控制器正常"
        case receiving = "连接仍有流量"
        case idle = "没有需要重置的旧连接"
        case device = "隧道网卡丢失"
        case routes = "隧道路由缺失"
        case controller = "控制器无响应"
        case dns = "物理 DNS 已变化"
        case exited = "内核已退出"
    }
    package enum Action: Equatable {
        case wait
        case probe
        case reset, restart, stop
    }
    private var path: String?
    private var settleUntil: Double = 0
    private var retryAfter: Double = 0
    private var restarts: [Double] = []
    private var failures = 0
    private var previous: Health?
    private var resetOnce = false
    package private(set) var stale = false
    private var healthySince: Double?
    package private(set) var summary = "正在检查网络"
    package private(set) var lastAction = "已启动"
    package private(set) var stopped = false

    package init(initialPath: String?) { path = initialPath }

    package mutating func observe(
        now: Double, path new: String?, wake: Bool, conflict: String?
    ) -> Action {
        if stopped { return .stop }
        if let conflict {
            summary = conflict
            stopped = true
            return .stop
        }
        if wake || new != path {
            lastAction = wake ? "检测到唤醒" : (new == nil ? "物理网络断开" : "检测到网络变化")
            path = new
            settleUntil = now + 2
            resetEvidence()
            stale = true
        }
        guard new != nil else {
            summary = "等待物理网络和默认路由"
            return .wait
        }
        guard now >= settleUntil else {
            summary = "等待网络稳定"
            return .wait
        }
        return .probe
    }

    package mutating func acknowledgePath() { stale = false }

    package mutating func assess(_ health: Health, now: Double) -> Action {
        guard !stopped, path != nil, now >= settleUntil else { return .wait }
        summary = health.rawValue
        if health == .local || health == .receiving || health == .idle {
            if health == .local && stale && !resetOnce {
                failures = 0
                previous = nil
                stale = false
                resetOnce = true
                lastAction = "网络稳定，重置旧连接"
                return .reset
            }
            if previous != nil {
                lastAction = "检查已恢复正常"
            } else if health == .receiving {
                lastAction = "连接有流量，保留现有连接"
            }
            previous = nil
            failures = 0
            stale = false
            if healthySince == nil { healthySince = now }
            if now - (healthySince ?? now) >= 60 { retryAfter = 0 }
            return .wait
        }
        healthySince = nil
        failures = previous == health ? failures + 1 : 1
        previous = health
        guard failures >= 2 else { return .wait }
        restarts.removeAll { now - $0 >= 300 }
        // Reconfiguring the resolver after a successful roam is not a local failure.
        if health == .dns {
            failures = 0
            stale = false
            lastAction = "物理 DNS 已变化，更新内核运行配置"
            return .restart
        }
        if restarts.count >= 3 {
            stopped = true
            summary = "五分钟内三次恢复仍未稳定，已停止接管"
            return .stop
        }
        let until = retryAfter
        guard now >= until else {
            summary += "，约 \(Int(ceil(until - now))) 秒后重试"
            return .wait
        }
        restarts.append(now)
        retryAfter = now + (restarts.count == 1 ? 5 : 15)
        failures = 0
        stale = false
        lastAction = health.rawValue + "，重启内核"
        return .restart
    }

    package mutating func resetResult(success: Bool) {
        summary = success ? "已重置连接，等待复查" : "重置失败，等待复查"
        if !success {
            previous = .controller
            failures = 1
        }
    }

    package mutating func restartResult(success: Bool) {
        summary = success ? "内核已重启，等待复查" : "重启失败，等待重试"
        if !success {
            previous = .exited
            failures = 1
        }
    }

    private mutating func resetEvidence() {
        previous = nil
        failures = 0
        resetOnce = false
        healthySince = nil
    }
}

/// ContinuousClock includes sleep, SuspendingClock does not. This also works
/// for a system daemon with no login-session UI and no power assertions.
package struct SleepDetector {
    package init() {}
    private var offset: Double = 0
    package mutating func sample(continuous: Double, awake: Double) -> Bool {
        let current = continuous - awake
        defer { offset = current }
        return current - offset >= 1
    }
}

package struct LoginCheck {
    package init() {}
    private var previous: uid_t?
    package mutating func switched(owner: uid_t, current: uid_t) -> Bool {
        defer { previous = current }
        return current != 0 && current != owner && previous == current
    }
}

/// One loop per active session. A probe never acts on observations from a previous link.
package struct NetworkWatch {
    package let link: any LinkSource
    package var policy: Recovery
    private var sleep = SleepDetector()
    private var generation = -1
    private var path: String?
    private var nextCheck = 0.0
    private var wokeDuringProbe = false
    package private(set) var checkSettings = false

    package init(link: any LinkSource = LinkMonitor()) {
        self.link = link
        path = link.fingerprint()
        policy = Recovery(initialPath: path)
    }

    package mutating func observe() -> Recovery.Action {
        let wake = sleep.sample(continuous: link.time, awake: link.uptime) || wokeDuringProbe
        wokeDuringProbe = false
        path = link.fingerprint()
        let action = policy.observe(now: link.time, path: path, wake: wake, conflict: nil)
        checkSettings = policy.stale || generation != link.generation || link.time >= nextCheck
        if action == .probe, checkSettings {
            generation = link.generation
            nextCheck = link.time + 60
        }
        return action
    }

    package mutating func recheck() { nextCheck = 0 }

    package mutating func stillCurrent() -> Bool {
        wokeDuringProbe = sleep.sample(continuous: link.time, awake: link.uptime)
        return !Task.isCancelled && !wokeDuringProbe && path != nil && path == link.fingerprint()
    }
}

extension Controller {
    /// Never drop working uploads, newly opened flows or connections we could not inspect.
    package func roamingHealth() async -> Recovery.Health {
        do {
            let before = try await read()
            guard before.connections?.isEmpty == false else { return .idle }
            try await Task.sleep(for: .seconds(1))
            return Self.activity(before: before, after: try await read())
        } catch { return .controller }
    }

    static func activity(before: Snapshot, after: Snapshot) -> Recovery.Health {
        guard let current = after.connections, !current.isEmpty else { return .idle }
        let prior = Dictionary(
            (before.connections ?? []).map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
        for flow in current {
            guard let previous = prior[flow.id] else { return .idle }
            if flow.download != previous.download || flow.upload != previous.upload { return .receiving }
        }
        return .local
    }
}
