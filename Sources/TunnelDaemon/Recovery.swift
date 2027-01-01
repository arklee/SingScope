import Foundation

/// All deadlines use time that includes sleep, never wall-clock time.
struct Recovery {
    enum Health: String, Sendable {
        case local = "网卡、路由和控制器正常"
        case receiving = "默认出站正在接收数据"
        case device = "隧道网卡丢失"
        case routes = "隧道路由缺失"
        case controller = "控制器无响应"
        case exited = "内核已退出"
    }
    enum Action: Equatable {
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
    private(set) var stale = false
    private var healthySince: Double?
    private(set) var summary = "正在检查隧道"
    private(set) var lastAction = "已启动"
    private(set) var stopped = false

    init(initialPath: String?) { path = initialPath }

    mutating func observe(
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

    mutating func assess(_ health: Health, now: Double) -> Action {
        guard !stopped, path != nil, now >= settleUntil else { return .wait }
        summary = health.rawValue
        if health == .local || health == .receiving {
            if health == .local && stale && !resetOnce {
                stale = false
                resetOnce = true
                lastAction = "网络稳定，重置旧连接"
                return .reset
            }
            if previous != nil {
                lastAction = "检查已恢复正常"
            } else if health == .receiving {
                lastAction = "默认出站有流量，保留现有连接"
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
        let until = max(retryAfter, restarts.count >= 3 ? restarts[0] + 300 : 0)
        guard now >= until else {
            summary += "，约 \(Int(ceil(until - now))) 秒后重试"
            return .wait
        }
        restarts.append(now)
        retryAfter = now + [5, 15, 60][restarts.count - 1]
        failures = 0
        stale = false
        lastAction = health.rawValue + "，重建隧道"
        return .restart
    }

    mutating func resetResult(success: Bool) {
        summary = success ? "已重置连接，等待复查" : "重置失败，等待复查"
        if !success {
            previous = .controller
            failures = 1
        }
    }

    mutating func restartResult(success: Bool) {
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
struct SleepDetector {
    private var offset: Double = 0
    mutating func sample(continuous: Double, awake: Double) -> Bool {
        let current = continuous - awake
        defer { offset = current }
        return current - offset >= 1
    }
}

struct LoginCheck {
    private var previous: uid_t?
    mutating func switched(owner: uid_t, current: uid_t) -> Bool {
        defer { previous = current }
        return current != 0 && current != owner && previous == current
    }
}
