import Foundation

/// All deadlines use time that includes sleep, never wall-clock time.
struct Recovery {
    enum Health: String, Sendable {
        case local = "网卡、路由和控制器正常"
        case receiving = "默认出站正在接收数据"
        case online = "默认出站可达"
        case dns = "DNS 解析失败"
        case upstream = "直连和默认出站均不可达"
        case proxy = "直连正常，默认出站不可达"
        case device = "隧道网卡丢失"
        case routes = "隧道路由缺失"
        case controller = "控制器无响应"
        case exited = "内核已退出"
    }
    enum Action: Equatable {
        case wait
        case probe(external: Bool)
        case reset, restart, stop
    }
    private var path: String?
    private var settleUntil: Double = 0
    private var probeAfter: Double = 0
    private var retryAfter: Double = 0
    private var restarts: [Double] = []
    private var failures = 0
    private var previous: Health?
    private var resetOnce = false
    private var rebuiltForProxy = false
    private(set) var stale = false
    private var verificationPending = true
    private var healthySince: Double?
    private(set) var summary = "正在检查隧道"
    private(set) var lastAction = "已启动"
    private(set) var stopped = false

    init(initialPath: String?) { path = initialPath }

    mutating func observe(
        now: Double, path new: String?, wake: Bool, conflict: String?,
        hasProbe: Bool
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
            verificationPending = true
            probeAfter = now
        }
        guard new != nil else {
            summary = "等待物理网络和默认路由"
            return .wait
        }
        guard now >= settleUntil else {
            summary = "等待网络稳定"
            return .wait
        }
        return .probe(external: hasProbe && verificationPending && now >= probeAfter)
    }

    mutating func assess(_ health: Health, now: Double, hasProbe: Bool) -> Action {
        guard !stopped, path != nil, now >= settleUntil else { return .wait }
        // A local heartbeat in between optional external retries does not prove recovery.
        if health == .local, hasProbe, verificationPending, now < probeAfter,
            previous == .upstream || previous == .dns || previous == .proxy
        {
            return .wait
        }
        summary = health.rawValue
        if health == .online || health == .local || health == .receiving {
            if health == .local && stale && !hasProbe && !resetOnce {
                stale = false
                resetOnce = true
                lastAction = "网络稳定，重置旧连接"
                return .reset
            }
            if previous != nil {
                lastAction = "检查已恢复正常"
            } else if health == .receiving {
                lastAction = "默认出站有流量，保留现有连接"
            } else if health == .online {
                lastAction = "默认出站检查通过"
            }
            previous = nil
            failures = 0
            stale = false
            verificationPending = false
            if healthySince == nil { healthySince = now }
            if now - (healthySince ?? now) >= 60 { retryAfter = 0 }
            return .wait
        }
        healthySince = nil
        verificationPending = true
        failures = previous == health ? failures + 1 : 1
        previous = health
        if health == .dns || health == .upstream {
            probeAfter = now + [5, 15, 30, 60][min(failures - 1, 3)]
            summary += "，等待上游恢复"
            return .wait
        }
        if health == .proxy {
            if rebuiltForProxy {
                summary += "，暂停重启"
                probeAfter = now + 60
                return .wait
            }
            probeAfter = now + 3
            guard failures >= 2 else { return .wait }
            if !resetOnce {
                resetOnce = true
                failures = 0
                lastAction = "重置内核连接"
                return .reset
            }
        }
        guard failures >= 2 else { return .wait }
        restarts.removeAll { now - $0 >= 300 }
        let until = max(retryAfter, restarts.count >= 3 ? restarts[0] + 300 : 0)
        guard now >= until else {
            summary += "，约 \(Int(ceil(until - now))) 秒后重试"
            return .wait
        }
        if health == .proxy { rebuiltForProxy = true }
        restarts.append(now)
        retryAfter = now + [5, 15, 60][restarts.count - 1]
        failures = 0
        stale = false
        probeAfter = now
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
        rebuiltForProxy = false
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
