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
    private var child: Process?
    private var secret = ""
    private var busy = false
    private var shutdown = false
    private var watch: Task<Void, Never>?
    private var activity: NSObjectProtocol?
    private let binary = URL(fileURLWithPath: TunnelID.core)

    init(owner: uid_t) { self.owner = owner }

    func status(_ reply: Reply) {
        if busy {
            reply("", "服务正在切换，请稍后刷新。")
            return
        }
        reply(child?.isRunning == true ? secret : "", "")
    }

    func start(_ raw: Data, reply: Reply) async {
        guard !busy, !shutdown, child?.isRunning != true else {
            reply("", "隧道已运行或正在切换。")
            return
        }
        busy = true
        defer { busy = false }
        do {
            discard()
            try TunnelGuard.check()
            guard geteuid() == 0 else { throw TunnelError("服务需要系统权限。") }
            let token = UUID().uuidString + UUID().uuidString
            let data = try TunnelProfile.render(raw, secret: token)
            try CoreCheck.validate(data, binary: binary)
            guard consoleUID() == owner, tunDevice() == nil else { throw TunnelError("用户或网卡状态已变化。") }
            try TunnelGuard.check()
            let process = Process()
            process.executableURL = binary
            process.arguments = ["run", "-c", "stdin"]
            process.currentDirectoryURL = URL(fileURLWithPath: "/var/empty")
            process.environment = ["HOME": "/var/empty", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.suddenTerminationDisabled], reason: "Active TUN")
            child = process
            try CoreCheck.feed(data, to: process)
            let api = Controller(port: TunnelProfile.port, secret: token)
            let end = ContinuousClock.now + .seconds(8)
            while process.isRunning && !shutdown && ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(150))
                guard let name = tunDevice(), (try? await api.read()) != nil else { continue }
                guard process.isRunning, !shutdown, consoleUID() == owner,
                    try TunnelGuard.inspect(own: name).isEmpty
                else { break }
                secret = token
                watch = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(4)) } catch { return }
                        await self?.verify(process, name: name)
                    }
                }
                reply(token, "")
                return
            }
            throw TunnelError("TUN 或控制器未就绪，已撤销本次启动。")
        } catch {
            await terminate()
            reply("", error.localizedDescription)
        }
    }

    private func verify(_ process: Process, name: String) async {
        guard child === process, !busy else { return }
        if !process.isRunning || consoleUID() != owner || tunDevice() != name
            || (try? TunnelGuard.inspect(own: name).isEmpty) == false
        {
            await stop { _, _ in }
        }
    }

    private func discard() {
        watch?.cancel()
        watch = nil
        secret = ""
        child = nil
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    private func terminate() async {
        if let p = child, p.isRunning {
            p.terminate()
            let end = ContinuousClock.now + .seconds(5)
            while p.isRunning, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(50)) }
            if p.isRunning {
                kill(p.processIdentifier, SIGKILL)
                p.waitUntilExit()
            }
        }
        discard()
    }

    func stop(_ reply: Reply) async {
        guard !busy else {
            reply("", "服务正在切换，请稍后重试。")
            return
        }
        busy = true
        await terminate()
        busy = false
        reply("", tunDevice() == nil ? "" : "内核已停止，隧道地址仍存在，请检查网络状态。")
    }

    func exitCleanly() async {
        shutdown = true
        while busy { try? await Task.sleep(for: .milliseconds(50)) }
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
            args[2].utf8.count == 40, args[2].allSatisfy({ $0.isHexDigit })
        else { exit(77) }
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let handler = Listener(owner: owner)
        let listener = NSXPCListener(machServiceName: TunnelID.service)
        listener.setConnectionCodeSigningRequirement(
            "identifier \"local.arkli.SingScope\" and cdhash H\"\(args[2])\"")
        listener.delegate = handler
        let engine = handler.engine
        let signalSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        signalSource.setEventHandler { Task { await engine.exitCleanly() } }
        signalSource.resume()
        listener.resume()
        withExtendedLifetime((signalSource, listener, handler)) { dispatchMain() }
    }
}
