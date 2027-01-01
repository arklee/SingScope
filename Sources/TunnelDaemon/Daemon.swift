import Darwin
import Foundation
import Monitor
import SystemConfiguration
import TunnelKit

typealias Reply = @Sendable (String, String) -> Void

private func consoleUID() -> uid_t {
    var uid: uid_t = 0
    _ = SCDynamicStoreCopyConsoleUser(nil, &uid, nil)
    return uid
}

private func tunDevice() -> String? {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0, let first else { return nil }
    defer { freeifaddrs(first) }
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let item = cursor {
        cursor = item.pointee.ifa_next
        guard let addr = item.pointee.ifa_addr, addr.pointee.sa_family == AF_INET else { continue }
        let name = String(cString: item.pointee.ifa_name)
        let ip = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
        if name.hasPrefix("utun"), ip.s_addr == inet_addr(TunnelProfile.address) { return name }
    }
    return nil
}

private actor Engine {
    private let owner: uid_t
    private let directory: URL
    private let binary = URL(fileURLWithPath: TunnelID.core)
    private var output: CoreOutput?
    private var child: Process?
    private var secret = ""
    private var busy = false
    private var stopping = false
    private var shutdown = false
    private var watch: Task<Void, Never>?
    private var activity: NSObjectProtocol?
    private var report = "未启动"
    private var lastEvent = ""

    init(owner: uid_t) {
        self.owner = owner
        let home = getpwuid(owner).map { String(cString: $0.pointee.pw_dir) } ?? "/var/empty"
        directory = URL(fileURLWithPath: home).appending(path: "Library/Application Support/SingScope")
    }

    func status(_ reply: Reply) {
        // The session stays active during a rebuild even when no child is running.
        reply(secret, "")
    }

    func recentLog(_ reply: Reply) { reply(output?.text() ?? "", "") }

    func diagnostics(_ reply: Reply) {
        reply(lastEvent.isEmpty ? report : report + "\n" + lastEvent, "")
    }

    private func event(_ text: String) {
        lastEvent = Date.now.formatted(date: .omitted, time: .standard) + " · " + text
    }

    func start(_ raw: Data, reply: Reply) async {
        guard !busy, !stopping, !shutdown, secret.isEmpty else {
            reply("", "隧道已运行或正在切换。")
            return
        }
        busy = true
        defer { busy = false }
        do {
            try TunnelGuard.check()
            guard geteuid() == 0 else { throw TunnelError("服务需要系统权限。") }
            let token = UUID().uuidString + UUID().uuidString
            let prepared = try TunnelProfile.prepare(raw, secret: token)
            let executable = binary
            let workDir = directory
            let uid = owner
            try await Task.detached {
                try CoreCheck.validate(prepared.config, binary: executable, directory: workDir, owner: uid)
            }.value
            guard !stopping, !shutdown else { throw CancellationError() }
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.suddenTerminationDisabled], reason: "Active TUN")
            let api = Controller(port: TunnelProfile.port, secret: token)
            try await launch(prepared.config, api: api)
            secret = token
            report = "隧道已启动"
            lastEvent = ""
            watch = Task { [weak self] in
                await self?.monitor(prepared, api: api)
            }
            reply(token, "")
        } catch {
            await terminateChild()
            discard()
            reply("", error.localizedDescription)
        }
    }

    private func launch(_ config: Data, api: Controller) async throws {
        try Task.checkCancellation()
        guard !shutdown, !stopping, consoleUID() == owner, tunDevice() == nil else {
            throw TunnelError("用户或网卡状态已变化。")
        }
        try TunnelGuard.check()
        let process = Process()
        process.executableURL = binary
        process.arguments = ["run", "--disable-color", "-c", "stdin"]
        process.currentDirectoryURL = directory
        process.environment = CoreCheck.environment(owner: owner)
        let capture = CoreOutput(process)
        output = capture
        child = process
        try CoreCheck.feed(config, to: process, output: capture)
        let end = ContinuousClock.now + .seconds(8)
        while process.isRunning && !shutdown && !stopping && ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(150))
            guard let name = tunDevice(), await api.alive() else { continue }
            guard process.isRunning, !shutdown, !stopping, consoleUID() == owner,
                try TunnelGuard.inspect(own: name).isEmpty
            else { break }
            return
        }
        if !process.isRunning {
            let detail = capture.text(afterExit: true, limit: 2048)
            if !detail.isEmpty { throw TunnelError(detail) }
        }
        throw TunnelError("TUN 或控制器未就绪，已撤销本次启动。")
    }

    private func monitor(_ profile: TunnelProfile.Prepared, api: Controller) async {
        var login = LoginCheck()
        var generation = -1
        var network: TunnelGuard.Inspection?
        var checkedDevice: String?
        var nextCheck = 0.0
        let link = LinkMonitor()
        var sleep = SleepDetector()
        var policy = Recovery(initialPath: link.fingerprint())
        var lastAction = policy.lastAction
        var forceWake = false
        while !Task.isCancelled, !shutdown, !stopping {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard !Task.isCancelled, !stopping, !shutdown else { return }
            let woke = sleep.sample(continuous: link.time, awake: link.uptime) || forceWake
            forceWake = false
            let running = child?.isRunning == true
            let device = running ? tunDevice() : nil
            // Route snapshots on link events, with a slow fallback for manual route edits.
            let revision = link.generation
            if woke || revision != generation || device != checkedDevice || link.time >= nextCheck {
                generation = revision
                checkedDevice = device
                network = try? TunnelGuard.inspectNetwork(own: device)
                nextCheck = link.time + (network == nil || network?.missingRoutes == true ? 3 : 60)
            }
            // A missed callback must not delay reconnect for the full fallback interval.
            let fingerprint = link.fingerprint()
            if network?.hasDefault == false && fingerprint != nil { nextCheck = 0 }
            let path = network?.hasDefault == true ? fingerprint : nil
            let switched = login.switched(owner: owner, current: consoleUID())
            let conflict = switched ? "登录用户已变化" : network?.conflicts.first
            let decision = policy.observe(now: link.time, path: path, wake: woke, conflict: conflict)
            report = policy.summary
            if policy.lastAction != lastAction {
                lastAction = policy.lastAction
                event(lastAction)
            }
            if decision == .stop {
                event("停止自动恢复")
                await stop { _, _ in }
                report = policy.summary
                return
            }
            guard case .probe = decision else { continue }
            let health: Recovery.Health
            if !running {
                health = .exited
            } else if device == nil {
                health = .device
            } else if network?.missingRoutes == true {
                health = .routes
            } else if !(await api.alive()) {
                health = .controller
            } else if policy.stale, await api.receivingTraffic(on: profile.final) {
                health = .receiving
            } else {
                health = .local
            }

            // Results from the old path must not cause a reset on the new one.
            guard !Task.isCancelled, !stopping, !shutdown else { return }
            forceWake = sleep.sample(continuous: link.time, awake: link.uptime)
            if forceWake || path != link.fingerprint() { continue }
            var pending = policy
            let action = pending.assess(health, now: link.time)
            report = pending.summary
            if action == .reset || action == .restart {
                guard
                    let current = try? TunnelGuard.inspectNetwork(
                        own: child?.isRunning == true ? tunDevice() : nil),
                    current.hasDefault, current.conflicts.isEmpty, consoleUID() == owner
                else { continue }
                guard path == link.fingerprint() else { continue }
                policy = pending
                report = policy.lastAction
                event(report)
                lastAction = policy.lastAction
                if action == .reset {
                    policy.resetResult(success: await api.resetConnections())
                } else {
                    nextCheck = 0
                    busy = true
                    await terminateChild()
                    do {
                        guard path == link.fingerprint() else { throw TunnelError("网络正在变化") }
                        try await launch(profile.config, api: api)
                        policy.restartResult(success: true)
                    } catch {
                        await terminateChild()
                        policy.restartResult(success: false)
                    }
                    busy = false
                }
                guard !Task.isCancelled, !stopping, !shutdown else { return }
                report = policy.summary
                event(report)
            } else {
                policy = pending
                if policy.lastAction != lastAction {
                    lastAction = policy.lastAction
                    event(lastAction)
                }
            }
        }
    }

    private func discard() {
        watch?.cancel()
        watch = nil
        secret = ""
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    private func terminateChild() async {
        if let p = child, p.isRunning {
            p.terminate()
            let end = ContinuousClock.now + .seconds(5)
            while p.isRunning, ContinuousClock.now < end {
                // Cleanup must still yield after the monitor has been cancelled.
                await Task.detached { try? await Task.sleep(for: .milliseconds(50)) }.value
            }
            if p.isRunning {
                kill(p.processIdentifier, SIGKILL)
                p.waitUntilExit()
            }
        }
        child = nil
    }

    func stop(_ reply: Reply) async {
        guard !stopping else {
            reply("", "服务正在停止。")
            return
        }
        stopping = true
        watch?.cancel()
        while busy { try? await Task.sleep(for: .milliseconds(50)) }
        await terminateChild()
        discard()
        report = "TUN 已停止"
        stopping = false
        reply("", tunDevice() == nil ? "" : "内核已停止，隧道地址仍存在，请检查网络状态。")
    }

    func exitCleanly() async {
        shutdown = true
        while stopping { try? await Task.sleep(for: .milliseconds(50)) }
        await stop { _, _ in }
        exit(0)
    }
}

final class Listener: NSObject, NSXPCListenerDelegate, TunnelControl {
    fileprivate let engine: Engine
    let owner: uid_t
    init(owner: uid_t) {
        self.owner = owner
        engine = Engine(owner: owner)
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == owner, consoleUID() == owner else { return false }
        connection.exportedInterface = NSXPCInterface(with: TunnelControl.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }
    func recentLog(reply: @escaping Reply) {
        let e = engine
        Task { await e.recentLog(reply) }
    }
    func diagnostics(reply: @escaping Reply) {
        let e = engine
        Task { await e.diagnostics(reply) }
    }
    func status(reply: @escaping Reply) {
        let e = engine
        Task { await e.status(reply) }
    }
    func start(_ profile: Data, reply: @escaping Reply) {
        guard profile.count <= TunnelProfile.limit else {
            reply("", "配置过大。")
            return
        }
        let e = engine
        Task { await e.start(profile, reply: reply) }
    }
    func stop(reply: @escaping Reply) {
        let e = engine
        Task { await e.stop(reply) }
    }
}

@main enum Daemon {
    static func main() {
        let args = CommandLine.arguments
        guard getuid() == 0, args.count == 3, let owner = uid_t(args[1]), owner >= 501,
            args[2].utf8.count <= 45
        else { exit(77) }
        let certificate = args[2].hasPrefix("leaf-")
        let digest = args[2].dropFirst(certificate ? 5 : 0)
        guard digest.utf8.count == 40, digest.allSatisfy({ $0.isHexDigit }) else { exit(77) }
        let match = certificate ? "certificate leaf =" : "cdhash"
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let handler = Listener(owner: owner)
        let listener = NSXPCListener(machServiceName: TunnelID.service)
        listener.setConnectionCodeSigningRequirement(
            "identifier \"local.arkli.SingScope\" and \(match) H\"\(digest)\"")
        listener.delegate = handler
        let engine = handler.engine
        let signalSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        signalSource.setEventHandler { Task { await engine.exitCleanly() } }
        signalSource.resume()
        listener.resume()
        withExtendedLifetime((signalSource, listener, handler)) { dispatchMain() }
    }
}
