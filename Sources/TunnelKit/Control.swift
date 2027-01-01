import Foundation

public enum TunnelID {
    public static let service = "local.arkli.SingScope.tunnel"
    public static let core = "/Library/PrivilegedHelperTools/" + service + "/sing-box"
    public static let plist = "/Library/LaunchDaemons/" + service + ".plist"
    public static var installed: Bool { FileManager.default.fileExists(atPath: plist) }
}

// No shell commands, executable names, paths, or arbitrary launch options.
@objc public protocol TunnelControl {
    func diagnostics(reply: @escaping @Sendable (String, String) -> Void)
    func status(reply: @escaping @Sendable (String, String) -> Void)
    func start(_ profile: Data, reply: @escaping @Sendable (String, String) -> Void)
    func stop(reply: @escaping @Sendable (String, String) -> Void)
}

public enum TunnelCommand: Sendable {
    case status, diagnostics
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
            connection.invalidationHandler = { response.finish("", "服务不可用，请检查安装包与应用版本。") }
            connection.interruptionHandler = { response.finish("", "特权服务连接中断。") }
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

public enum CoreCheck {
    public static func validate(_ config: Data, binary: URL, directory: URL? = nil) throws {
        let proc = Process()
        proc.executableURL = binary
        proc.arguments = ["check", "-c", "stdin"]
        proc.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": "/var/empty"]
        proc.currentDirectoryURL = directory ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try feed(config, to: proc)
        let end = ContinuousClock.now + .seconds(6)
        while proc.isRunning && ContinuousClock.now < end { Thread.sleep(forTimeInterval: 0.03) }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
            throw TunnelError("内核检查超时。")
        }
        guard proc.terminationStatus == 0 else { throw TunnelError("sing-box 检查未通过，请检查出站和规则。") }
    }

    public static func feed(_ config: Data, to proc: Process) throws {
        let input = Pipe()
        proc.standardInput = input
        try proc.run()
        let writer = input.fileHandleForWriting
        defer { try? writer.close() }
        do { try writer.write(contentsOf: config) } catch {
            if proc.isRunning { proc.terminate() }
            throw error
        }
    }
}
