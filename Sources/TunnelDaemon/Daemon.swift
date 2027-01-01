import Darwin
import Foundation
import Monitor
import SystemConfiguration
import TunnelKit

typealias Reply = @Sendable (String, String) -> Void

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
    private let dnsManager = TunnelDNSManager()
    private var output: CoreOutput?
    private var child: Process?
    private var secret = ""
    private var controllerPort: UInt16 = TunnelProfile.port
    private var busy = false
    private var stopping = false
    private var shutdown = false
    private var activity: NSObjectProtocol?
    private var report = "未启动"
    private var watch: Task<Void, Never>?
    private var mixedPort = TunnelProfile.defaultMixedPort
    private var hasUI = false

    init(owner: uid_t) {
        self.owner = owner
        let home = getpwuid(owner).map { String(cString: $0.pointee.pw_dir) } ?? "/var/empty"
        directory = URL(fileURLWithPath: home).appending(path: "Library/Application Support/SingScope")
    }

    func restoreStaleDNS() async {
        guard secret.isEmpty, !busy, !stopping else { return }
        do { try await dnsManager.restore() } catch { report = error.localizedDescription }
    }

    private var sessionToken: String {
        secret.isEmpty ? "" : "\(controllerPort):\(secret):\(mixedPort):\(hasUI ? 1 : 0)"
    }

    func status(_ reply: Reply) {
        reply(sessionToken, "")
    }

    func recentLog(_ reply: Reply) {
        reply(output?.text() ?? "", "")
    }

    func diagnostics(_ reply: Reply) {
        reply(report, "")
    }

    func start(_ raw: Data, reply: Reply) async {
        guard !busy, !stopping, !shutdown, secret.isEmpty else {
            reply("", "TUN 已在运行或正在切换。")
            return
        }
        busy = true
        defer { busy = false }
        do {
            guard geteuid() == 0 else { throw TunnelError("服务需要系统权限。") }
            try await dnsManager.restore()
            let token = UUID().uuidString + UUID().uuidString
            let pickedPort = try TunnelGuard.pickFreePort(preferred: TunnelProfile.port)
            let physicalDNS = await dnsManager.detectPhysicalDNS()
            let uiPath = WebUIManager.activeRelativePath(in: directory)
            let prepared = try TunnelProfile.prepare(
                raw,
                options: .init(
                    tunEnabled: true,
                    mixedPort: TunnelProfile.defaultMixedPort,
                    controllerPort: pickedPort,
                    secret: token,
                    localDNSFallback: physicalDNS,
                    externalUIPath: uiPath))
            try TunnelGuard.checkPort(prepared.mixedPort, label: "本机代理")

            let executable = binary
            let workDir = directory
            let uid = owner
            try await Task.detached {
                try CoreCheck.validate(prepared.config, binary: executable, directory: workDir, owner: uid)
            }.value

            guard !stopping, !shutdown else { throw CancellationError() }
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.suddenTerminationDisabled], reason: "Active TUN")
            let api = Controller(port: pickedPort, secret: token)
            try await launch(prepared.config, api: api)
            if prepared.hasDNS {
                try await dnsManager.enable()
            }
            guard !stopping, !shutdown, child?.isRunning == true else { throw TunnelError("TUN 启动已中止。") }
            mixedPort = prepared.mixedPort
            hasUI = prepared.hasExternalUI
            controllerPort = pickedPort
            secret = token
            report = "TUN 运行中"
            watch = Task { [weak self] in
                await self?.monitor(
                    raw: raw, prepared: prepared, api: api, dns: physicalDNS, uiPath: uiPath)
            }
            reply(sessionToken, "")
        } catch {
            var reason = error.localizedDescription
            do { try await dnsManager.restore() } catch { reason += " " + error.localizedDescription }
            await terminateChild()
            discard()
            report = reason
            reply("", reason)
        }
    }

    private func launch(_ config: Data, api: Controller) async throws {
        try Task.checkCancellation()
        guard !shutdown, !stopping else { throw CancellationError() }
        guard tunDevice() == nil else {
            throw TunnelError("已存在同地址隧道网卡，请先停止旧实例。")
        }
        let process = Process()
        process.executableURL = binary
        process.arguments = ["run", "--disable-color", "-c", "stdin"]
        process.currentDirectoryURL = directory
        process.environment = CoreCheck.environment(owner: owner)
        let capture = CoreOutput(process)
        output = capture
        child = process

        process.terminationHandler = { [weak self] terminated in
            Task { await self?.handleChildExit(terminated) }
        }

        try CoreCheck.feed(config, to: process, output: capture)
        let end = ContinuousClock.now + .seconds(8)
        while process.isRunning && !shutdown && !stopping && ContinuousClock.now < end {
            if tunDevice() != nil, await api.alive(), process.isRunning, !shutdown, !stopping {
                return
            }
            await Task.detached { try? await Task.sleep(for: .milliseconds(150)) }.value
        }

        if !process.isRunning {
            let detail = capture.text(afterExit: true, limit: 2048)
            if !detail.isEmpty { throw TunnelError(detail) }
        }
        throw TunnelError("TUN 或控制器未在 8 秒内就绪，已撤销本次启动。")
    }

    private func handleChildExit(_ terminated: Process) async {
        guard child === terminated else { return }
        child = nil
        if stopping || shutdown || busy { return }
        report = "内核已退出，等待恢复"
        do { try await dnsManager.restore() } catch { report = error.localizedDescription }
    }

    private func monitor(
        raw: Data, prepared: TunnelProfile.Prepared, api: Controller, dns: String, uiPath: String?
    ) async {
        var network = NetworkWatch()
        var login = LoginCheck()
        var physicalDNS = dns
        var settingsFailures = 0
        var lastDevice: String?
        var routes: TunnelGuard.Inspection?
        while !Task.isCancelled, !stopping, !shutdown {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            var uid: uid_t = 0
            _ = SCDynamicStoreCopyConsoleUser(nil, &uid, nil)
            if login.switched(owner: owner, current: uid) {
                await endRecovery("登录用户已切换")
                return
            }
            guard network.observe() == .probe else {
                report = network.policy.summary
                continue
            }

            let running = child?.isRunning == true
            let device = running ? tunDevice() : nil
            if network.checkSettings || device != lastDevice || routes == nil {
                lastDevice = device
                routes = try? TunnelGuard.inspectNetwork(own: device)
            }
            guard let routes, routes.hasDefault else {
                network.recheck()
                report = "等待物理默认路由"
                continue
            }
            if let conflict = routes.conflicts.first {
                await endRecovery(conflict)
                return
            }
            let currentDNS = prepared.usesPhysicalDNS ? await dnsManager.detectPhysicalDNS() : physicalDNS
            let health: Recovery.Health
            if !running {
                health = .exited
            } else if device == nil {
                health = .device
            } else if routes.missingRoutes {
                network.recheck()
                health = .routes
            } else if currentDNS != physicalDNS {
                health = .dns
            } else if !(await api.alive()) {
                health = .controller
            } else if network.policy.stale {
                health = await api.roamingHealth()
            } else {
                health = .local
            }
            guard network.stillCurrent(), !stopping, !shutdown else { continue }

            if prepared.hasDNS, network.checkSettings, running, device != nil, child?.isRunning == true {
                do {
                    try await dnsManager.enable()
                    settingsFailures = 0
                } catch {
                    guard !Task.isCancelled else { return }
                    settingsFailures += 1
                    network.recheck()
                    report = error.localizedDescription
                    if settingsFailures >= 2 {
                        await endRecovery(report)
                        return
                    }
                    continue
                }
            }
            guard network.stillCurrent(), !stopping, !shutdown else { continue }
            let action = network.policy.assess(health, now: network.link.time)
            report = network.policy.summary
            if health == .local || health == .receiving || health == .idle {
                report += prepared.hasDNS ? " · DNS 接管" : " · 系统 DNS"
            }
            switch action {
            case .stop:
                await endRecovery(network.policy.summary)
                return
            case .reset:
                network.policy.resetResult(success: await api.resetConnections())
                if !Task.isCancelled { report = network.policy.summary }
            case .restart:
                busy = true
                defer { busy = false }
                network.recheck()
                report = network.policy.lastAction
                do {
                    // Re-render the session snapshot. Never load edits from disk during recovery.
                    let next = try TunnelProfile.prepare(
                        raw,
                        options: .init(
                            tunEnabled: true, controllerPort: controllerPort, secret: secret,
                            localDNSFallback: currentDNS, externalUIPath: uiPath))
                    try Task.checkCancellation()
                    await terminateChild()
                    guard network.stillCurrent(), !stopping, !shutdown else { throw CancellationError() }
                    let current = try TunnelGuard.inspectNetwork(own: nil)
                    guard current.hasDefault, current.conflicts.isEmpty else { throw TunnelError("等待物理网络恢复") }
                    try TunnelGuard.checkPort(controllerPort, label: "控制器")
                    try TunnelGuard.checkPort(mixedPort, label: "本机代理")
                    try await launch(next.config, api: api)
                    if next.hasDNS { try await dnsManager.enable() }
                    guard child?.isRunning == true else { throw TunnelError("重启后内核已退出") }
                    physicalDNS = currentDNS
                    network.policy.restartResult(success: true)
                    report = network.policy.summary
                } catch {
                    await terminateChild()
                    network.policy.restartResult(success: false)
                    report = network.policy.summary + " · " + error.localizedDescription
                    do { try await dnsManager.restore() } catch { report = error.localizedDescription }
                }
            default: break
            }
        }
    }

    private func endRecovery(_ reason: String) async {
        guard !stopping, !shutdown, !Task.isCancelled else { return }
        await stop { _, _ in }
        report = report == "TUN 已停止" ? reason : reason + " · " + report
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
        guard let p = child else { return }
        child = nil
        if p.isRunning {
            p.terminate()
            let end = ContinuousClock.now + .seconds(5)
            while p.isRunning, ContinuousClock.now < end {
                await Task.detached { try? await Task.sleep(for: .milliseconds(50)) }.value
            }
            if p.isRunning {
                kill(p.processIdentifier, SIGKILL)
                p.waitUntilExit()
            }
        }
    }

    func stop(_ reply: Reply) async {
        guard !stopping else {
            reply("", "服务正在停止。")
            return
        }
        stopping = true
        watch?.cancel()
        while busy {
            await Task.detached { try? await Task.sleep(for: .milliseconds(50)) }.value
        }
        var failure = ""
        do { try await dnsManager.restore() } catch { failure = error.localizedDescription }
        await terminateChild()
        discard()
        if tunDevice() != nil { failure += " 内核已停止，隧道地址仍存在，请检查网络状态。" }
        report = failure.isEmpty ? "TUN 已停止" : failure
        stopping = false
        reply("", failure)
    }

    func exitCleanly() async {
        shutdown = true
        while stopping {
            await Task.detached { try? await Task.sleep(for: .milliseconds(50)) }.value
        }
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

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection)
        -> Bool
    {
        // Rely on effectiveUserIdentifier + code signing requirement instead of flaky consoleUID().
        guard connection.effectiveUserIdentifier == owner else { return false }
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
        // Recover system DNS if the daemon previously crashed before restoring it.
        Task { await engine.restoreStaleDNS() }
        let signalSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        signalSource.setEventHandler { Task { await engine.exitCleanly() } }
        signalSource.resume()
        listener.resume()
        withExtendedLifetime((signalSource, listener, handler)) { dispatchMain() }
    }
}
