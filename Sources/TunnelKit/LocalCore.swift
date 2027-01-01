import Darwin
import Foundation
import Monitor

/// Runs sing-box as the current user for system-proxy mode (no root, no helper required).
public actor LocalCore {
    public struct StartResult: Sendable {
        public let secret: String
        public let controllerPort: UInt16
        public let mixedPort: UInt16
        public let hasUserExternalUI: Bool
    }

    private let binary: URL
    private let directory: URL
    private var process: Process?
    private var output: CoreOutput?
    private var secret = ""
    private var runningControllerPort: UInt16 = TunnelProfile.port
    private var runningMixedPort: UInt16 = TunnelProfile.defaultMixedPort
    private var intentionalStop = false
    private var onUnexpectedExit: (@Sendable (String) -> Void)?

    public init(
        binary: URL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/sing-box"),
        directory: URL = URL.applicationSupportDirectory.appending(path: "SingScope")
    ) {
        self.binary = binary
        self.directory = directory
    }

    public func setExitHandler(_ handler: (@Sendable (String) -> Void)?) {
        self.onUnexpectedExit = handler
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
        if process?.isRunning == true {
            await stop()
        }
        intentionalStop = false
        let token = UUID().uuidString + UUID().uuidString
        let controllerPort = try TunnelGuard.pickFreePort(preferred: TunnelProfile.port)
        let prepared = try TunnelProfile.prepare(
            raw,
            options: .init(
                tunEnabled: false,
                mixedPort: mixedPort,
                controllerPort: controllerPort,
                secret: token))
        try TunnelGuard.checkPort(prepared.mixedPort, label: "本机代理")

        let bin = binary
        let workDir = directory
        try await Task.detached {
            try CoreCheck.validate(prepared.config, binary: bin, directory: workDir)
        }.value

        let proc = Process()
        proc.executableURL = binary
        proc.arguments = ["run", "--disable-color", "-c", "stdin"]
        proc.currentDirectoryURL = directory
        let capture = CoreOutput(proc)
        output = capture
        process = proc

        proc.terminationHandler = { [weak self] terminated in
            Task {
                await self?.handleExit(terminated)
            }
        }

        try CoreCheck.feed(prepared.config, to: proc, output: capture)
        let api = Controller(port: controllerPort, secret: token)
        let deadline = ContinuousClock.now + .seconds(6)
        while proc.isRunning && ContinuousClock.now < deadline {
            if await api.alive() {
                secret = token
                runningControllerPort = controllerPort
                runningMixedPort = prepared.mixedPort
                return StartResult(
                    secret: token,
                    controllerPort: controllerPort,
                    mixedPort: prepared.mixedPort,
                    hasUserExternalUI: prepared.hasUserExternalUI)
            }
            await Task.detached { try? await Task.sleep(for: .milliseconds(120)) }.value
        }

        let detail = capture.text(afterExit: !proc.isRunning, limit: 2048)
        await stop()
        throw TunnelError(detail.isEmpty ? "sing-box 未能在预期时间内就绪。" : detail)
    }

    public func stop() async {
        intentionalStop = true
        guard let proc = process else {
            secret = ""
            return
        }
        process = nil
        if proc.isRunning {
            proc.terminate()
            let end = ContinuousClock.now + .seconds(5)
            while proc.isRunning && ContinuousClock.now < end {
                await Task.detached { try? await Task.sleep(for: .milliseconds(50)) }.value
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
                proc.waitUntilExit()
            }
        }
        secret = ""
    }

    /// Best-effort synchronous cleanup for application termination.
    public nonisolated func terminateImmediately() {
        Task { await self.stop() }
    }

    private func handleExit(_ terminated: Process) {
        guard process === terminated else { return }
        process = nil
        let wasIntentional = intentionalStop
        secret = ""
        guard !wasIntentional else { return }
        let detail = output?.text(afterExit: true, limit: 1024) ?? ""
        let message = detail.isEmpty
            ? "sing-box 已退出（状态码 \(terminated.terminationStatus)）。"
            : detail
        onUnexpectedExit?(message)
    }
}
