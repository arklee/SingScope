import Darwin
import Foundation
import Monitor

/// Runs sing-box as the current user for system-proxy mode (no root, no helper required).
public actor LocalCore {
    public struct StartResult: Sendable {
        public let secret: String
        public let controllerPort: UInt16
        public let mixedPort: UInt16
        public let hasExternalUI: Bool
    }

    private let binary: URL
    private let directory: URL
    private(set) var process: Process?
    private var terminating: Task<Void, Never>?
    private var output: CoreOutput?
    private var secret = ""
    private var runningControllerPort: UInt16 = TunnelProfile.port
    private var runningMixedPort: UInt16 = TunnelProfile.defaultMixedPort
    private var session: TunnelProfile.Prepared?
    public var hasSession: Bool { session != nil }

    public init(
        binary: URL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/sing-box"),
        directory: URL = URL.applicationSupportDirectory.appending(path: "SingScope")
    ) {
        self.binary = binary
        self.directory = directory
    }

    public var isRunning: Bool {
        process?.isRunning == true && !secret.isEmpty
    }

    public var activeSecret: String { secret }
    public var activeControllerPort: UInt16 { runningControllerPort }
    public var activeMixedPort: UInt16 { runningMixedPort }

    public func recentLog() -> String {
        output?.text() ?? ""
    }

    public func start(raw: Data, mixedPort: UInt16) async throws -> StartResult {
        await stop()
        let token = UUID().uuidString + UUID().uuidString
        let controllerPort = try TunnelGuard.pickFreePort(preferred: TunnelProfile.port)
        let uiPath = WebUIManager.activeRelativePath(in: directory)
        let prepared = try TunnelProfile.prepare(
            raw,
            options: .init(
                tunEnabled: false,
                mixedPort: mixedPort,
                controllerPort: controllerPort,
                secret: token,
                externalUIPath: uiPath))
        try TunnelGuard.checkPort(prepared.mixedPort, label: "本机代理")

        let bin = binary
        let workDir = directory
        try await Task.detached {
            try CoreCheck.validate(prepared.config, binary: bin, directory: workDir)
        }.value

        try await launch(prepared, token: token)
        session = prepared
        secret = token
        runningControllerPort = controllerPort
        runningMixedPort = prepared.mixedPort
        return StartResult(
            secret: token, controllerPort: controllerPort, mixedPort: prepared.mixedPort,
            hasExternalUI: prepared.hasExternalUI)
    }

    public func recover() async throws {
        guard let prepared = session else { throw CancellationError() }
        let token = secret
        await terminateChild()
        try Task.checkCancellation()
        guard session != nil, token == secret else { throw CancellationError() }
        try TunnelGuard.checkPort(prepared.controllerPort, label: "控制器")
        try TunnelGuard.checkPort(prepared.mixedPort, label: "本机代理")
        try await launch(prepared, token: token)
    }

    private func launch(_ prepared: TunnelProfile.Prepared, token: String) async throws {
        try Task.checkCancellation()
        let proc = Process()
        proc.executableURL = binary
        proc.arguments = ["run", "--disable-color", "-c", "stdin"]
        proc.currentDirectoryURL = directory
        let capture = CoreOutput(proc)
        output = capture
        process = proc

        do { try CoreCheck.feed(prepared.config, to: proc, output: capture) } catch {
            await terminateChild()
            throw error
        }
        let api = Controller(port: prepared.controllerPort, secret: token)
        let deadline = ContinuousClock.now + .seconds(6)
        while process === proc && proc.isRunning && !Task.isCancelled && ContinuousClock.now < deadline {
            if await api.alive(), process === proc, proc.isRunning, !Task.isCancelled { return }
            await Task.detached { try? await Task.sleep(for: .milliseconds(120)) }.value
        }

        let detail = capture.text(afterExit: !proc.isRunning, limit: 2048)
        if process === proc { await terminateChild() }
        throw TunnelError(detail.isEmpty ? "sing-box 未能在预期时间内就绪。" : detail)
    }

    public func stop() async {
        session = nil
        secret = ""
        await terminateChild()
    }

    private func terminateChild() async {
        if let terminating {
            await terminating.value
            return
        }
        guard let proc = process else { return }
        process = nil
        let cleanup = Task.detached {
            guard proc.isRunning else { return }
            proc.terminate()
            let end = ContinuousClock.now + .seconds(5)
            while proc.isRunning && ContinuousClock.now < end {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
                proc.waitUntilExit()
            }
        }
        terminating = cleanup
        await cleanup.value
        terminating = nil
    }
}
