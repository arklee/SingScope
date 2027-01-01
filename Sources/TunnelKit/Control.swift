import Foundation

public enum TunnelID {
    public static let service = "local.arkli.SingScope.tunnel"
    public static let core = "/Library/PrivilegedHelperTools/" + service + "/sing-box"
    public static let plist = "/Library/LaunchDaemons/" + service + ".plist"
    public static var installed: Bool { FileManager.default.fileExists(atPath: plist) }
}

// No shell commands, executable names, paths, or arbitrary launch options.
@objc public protocol TunnelControl {
    func recentLog(reply: @escaping @Sendable (String, String) -> Void)
    func diagnostics(reply: @escaping @Sendable (String, String) -> Void)
    func status(reply: @escaping @Sendable (String, String) -> Void)
    func start(_ profile: Data, reply: @escaping @Sendable (String, String) -> Void)
    func stop(reply: @escaping @Sendable (String, String) -> Void)
}

public enum TunnelCommand: Sendable {
    case status, diagnostics, recentLog
    case start(Data)
    case stop
}

public enum TunnelClient {
    public static func send(_ command: TunnelCommand) async throws -> String {
        let connection = NSXPCConnection(machServiceName: TunnelID.service, options: .privileged)
        return try await request(command, on: connection)
    }

    static func request(_ command: TunnelCommand, on connection: NSXPCConnection) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let response = Response(connection, continuation)
            connection.remoteObjectInterface = NSXPCInterface(with: TunnelControl.self)
            connection.invalidationHandler = {
                response.finish("", "TUN 后台助手连接失败，可能是版本或签名不一致，请点击「更新助手…」重新授权。")
            }
            connection.interruptionHandler = {
                response.finish("", "TUN 后台助手连接中断，可能是版本或签名不一致，请点击「更新助手…」重新授权。")
            }
            connection.resume()
            DispatchQueue.global().asyncAfter(deadline: .now() + 30) { [weak response] in
                response?.finish("", "服务响应超时，请刷新状态。")
            }
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
                response.finish("", "无法连接特权服务，请检查版本及签名。")
            }
            guard let helper = proxy as? TunnelControl else {
                response.finish("", "服务接口不可用。")
                return
            }
            let reply: @Sendable (String, String) -> Void = { response.finish($0, $1) }
            switch command {
            case .recentLog: helper.recentLog(reply: reply)
            case .diagnostics: helper.diagnostics(reply: reply)
            case .status: helper.status(reply: reply)
            case .start(let data): helper.start(data, reply: reply)
            case .stop: helper.stop(reply: reply)
            }
        }
    }

    private final class Response: @unchecked Sendable {
        let lock = NSLock()
        let connection: NSXPCConnection
        var continuation: CheckedContinuation<String, Error>?
        init(_ connection: NSXPCConnection, _ continuation: CheckedContinuation<String, Error>) {
            self.connection = connection
            self.continuation = continuation
        }
        func finish(_ secret: String, _ error: String) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            guard let pending else { return }
            connection.invalidate()
            if error.isEmpty {
                pending.resume(returning: secret)
            } else {
                pending.resume(throwing: TunnelError(error))
            }
        }
    }
}

/// Drain continuously so a verbose core cannot stall on a full pipe.
/// A single launch owns its capture, including any trailing output after exit.
public final class CoreOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let finished = DispatchGroup()
    private let pipe = Pipe()

    public init(_ process: Process) {
        process.standardError = pipe
        process.standardOutput = pipe
    }

    public func read() {
        finished.enter()
        DispatchQueue.global(qos: .utility).async { [self] in
            defer { finished.leave() }
            let input = pipe.fileHandleForReading
            while true {
                let chunk = input.availableData
                if chunk.isEmpty { return }
                lock.withLock {
                    data.append(chunk)
                    if data.count > 32768 { data.removeFirst(data.count - 32768) }
                }
            }
        }
    }

    public func text(afterExit: Bool = false, limit: Int = 32768) -> String {
        if afterExit { _ = finished.wait(timeout: .now() + 0.5) }
        return lock.withLock {
            String(decoding: data.suffix(limit), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

public enum CoreCheck {
    public static func environment(owner: uid_t?) -> [String: String] {
        var env = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": "/var/empty"]
        // Use the CLI's native filemanager for owner-aware log and cache creation.
        if let owner, let account = getpwuid(owner) {
            env["SUDO_UID"] = String(owner)
            env["SUDO_GID"] = String(account.pointee.pw_gid)
        }
        return env
    }

    public static func validate(_ config: Data, binary: URL, directory: URL? = nil, owner: uid_t? = nil) throws
    {
        let proc = Process()
        proc.executableURL = binary
        proc.arguments = ["check", "--disable-color", "-c", "stdin"]
        proc.environment = environment(owner: owner)
        proc.currentDirectoryURL = directory ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let output = CoreOutput(proc)
        try feed(config, to: proc, output: output)
        let end = ContinuousClock.now + .seconds(6)
        while proc.isRunning && ContinuousClock.now < end { Thread.sleep(forTimeInterval: 0.03) }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
            throw TunnelError("内核检查超时。")
        }
        guard proc.terminationStatus == 0 else {
            let detail = output.text(afterExit: true, limit: 2048)
            throw TunnelError(detail.isEmpty ? "sing-box 检查未通过。" : detail)
        }
    }

    public static func feed(_ config: Data, to proc: Process, output: CoreOutput? = nil) throws {
        let input = Pipe()
        proc.standardInput = input
        try proc.run()
        output?.read()
        let writer = input.fileHandleForWriting
        defer { try? writer.close() }
        do { try writer.write(contentsOf: config) } catch {
            if proc.isRunning { proc.terminate() }
            throw error
        }
    }
}
