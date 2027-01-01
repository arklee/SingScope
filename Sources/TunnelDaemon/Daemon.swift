import Darwin
import Foundation
import Monitor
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

    init(owner: uid_t) {
        self.owner = owner
        let home = getpwuid(owner).map { String(cString: $0.pointee.pw_dir) } ?? "/var/empty"
        directory = URL(fileURLWithPath: home).appending(path: "Library/Application Support/SingScope")
    }

    func restoreStaleDNS() async {
        await dnsManager.restore()
    }

    private var sessionToken: String {
        secret.isEmpty ? "" : "\(controllerPort):\(secret)"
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
            let token = UUID().uuidString + UUID().uuidString
            let pickedPort = try TunnelGuard.pickFreePort(preferred: TunnelProfile.port)
            let physicalDNS = await dnsManager.detectPhysicalDNS()
            let prepared = try TunnelProfile.prepare(
                raw,
                options: .init(
                    tunEnabled: true,
                    mixedPort: TunnelProfile.defaultMixedPort,
                    controllerPort: pickedPort,
                    secret: token,
                    localDNSFallback: physicalDNS))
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
                await dnsManager.enable(tunDNS: TunnelProfile.tunDNS)
            }
            controllerPort = pickedPort
            secret = token
            report = "TUN 运行中"
            reply(sessionToken, "")
        } catch {
            await dnsManager.restore()
            await terminateChild()
            discard()
            report = error.localizedDescription
            reply("", error.localizedDescription)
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
            if tunDevice() != nil, await api.alive() {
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
        if stopping || shutdown { return }
        await dnsManager.restore()
        let detail = output?.text(afterExit: true, limit: 1024) ?? ""
        report = detail.isEmpty
            ? "内核已退出（状态码 \(terminated.terminationStatus)）"
            : detail
        discard()
    }

    private func discard() {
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
        while busy {
            await Task.detached { try? await Task.sleep(for: .milliseconds(50)) }.value
        }
        await dnsManager.restore()
        await terminateChild()
        discard()
        report = "TUN 已停止"
        stopping = false
        reply("", tunDevice() == nil ? "" : "内核已停止，隧道地址仍存在，请检查网络状态。")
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

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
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
