import Darwin
import Foundation
import Monitor

/// A login-session agent, never a system daemon. Closing the GUI leaves the job running.
public actor CoreService {
    public static let shared = CoreService(
        directory: URL.applicationSupportDirectory.appending(path: "SingScope"),
        executable: Bundle.main.bundleURL.appending(path: "Contents/Helpers/sing-box"),
        label: "local.arkli.SingScope.core", port: 19091)

    let directory, executable: URL
    private let label: String
    private let apiPort: UInt16
    private var domain: String { "gui/\(getuid())" }
    private var target: String { domain + "/" + label }
    private var source: URL { directory.appending(path: "config.json") }
    private var active: URL { directory.appending(path: "active.json") }
    private var plist: URL { directory.appending(path: "job.plist") }
    private var log: URL { directory.appending(path: "core.log") }
    private var busy = false
    private let files = FileManager.default

    init(directory: URL, executable: URL, label: String, port: UInt16) {
        self.directory = directory
        self.executable = executable
        self.label = label
        apiPort = port
    }

    private func prepare() throws {
        try files.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    private func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public func editableFile() throws -> URL {
        try prepare()
        if !files.fileExists(atPath: source.path) {
            try write(LocalProfile.example(), to: source)
        }
        return source
    }

    public func logFile() -> URL { log }

    private func command(_ bin: URL, _ args: [String], capture: Bool = false) throws -> (Int32, String) {
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = args
        proc.currentDirectoryURL = directory
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        let temp = directory.appending(path: ".diagnostic-" + UUID().uuidString)
        defer { if capture { try? files.removeItem(at: temp) } }
        if capture {
            try write(Data(), to: temp)
            proc.standardError = try FileHandle(forWritingTo: temp)
        }
        try proc.run()
        let deadline = ContinuousClock.now + .seconds(12)
        while proc.isRunning {
            if ContinuousClock.now >= deadline {
                proc.terminate()
                Thread.sleep(forTimeInterval: 0.2)
                if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
                throw ServiceError("操作超时，请检查本机服务和配置。")
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        let output = capture ? String(decoding: try Data(contentsOf: temp).suffix(800), as: UTF8.self) : ""
        return (proc.terminationStatus, output)
    }

    private func launch(_ args: [String]) throws -> Int32 {
        try command(URL(fileURLWithPath: "/bin/launchctl"), args).0
    }

    private func loaded() throws -> Bool {
        let status = try launch(["print", target])
        guard status == 0 || status == 113 || status == 3 else {
            throw ServiceError("无法查询 launchd 服务（\(status)）。")
        }
        return status == 0
    }

    public func current() throws -> LocalProfile? {
        guard files.fileExists(atPath: directory.path), try loaded() else { return nil }
        return try LocalProfile(Data(contentsOf: active), apiPort: apiPort, existing: true)
    }

    private func validated(trial: Data? = nil) throws -> LocalProfile {
        guard files.isExecutableFile(atPath: executable.path) else {
            throw ServiceError("未找到内置 sing-box，请使用打包后的 SingScope.app。")
        }
        let profile = try LocalProfile(trial ?? Data(contentsOf: editableFile()), apiPort: apiPort, managedTrial: trial != nil)
        let file = directory.appending(path: ".check-\(UUID().uuidString).json")
        defer { try? files.removeItem(at: file) }
        try write(profile.data, to: file)
        let (code, detail) = try command(executable, ["check", "-c", file.path], capture: true)
        guard code == 0 else { throw ServiceError("配置检查失败。\n" + detail) }
        return profile
    }

    private func lock() throws -> Int32 {
        guard !busy else { throw ServiceError("正在操作内核，请稍后重试。") }
        try prepare()
        let fd = open(directory.appending(path: ".lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ServiceError("无法打开服务锁。") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw ServiceError("另一实例正在操作内核。")
        }
        busy = true
        return fd
    }

    public func check() throws -> LocalProfile {
        let fd = try lock()
        defer {
            close(fd)
            busy = false
        }
        return try validated()
    }

    private func unload() async throws {
        guard try loaded() else { return }
        guard try launch(["bootout", target]) == 0 else { throw ServiceError("停止服务失败。") }
        for _ in 0..<40 {
            if try !loaded() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ServiceError("等待旧服务退出超时。")
    }

    public func stop() async throws {
        let fd = try lock()
        defer {
            close(fd)
            busy = false
        }
        try await unload()
        if files.fileExists(atPath: active.path) { try files.removeItem(at: active) }
    }

    // A controller on an already occupied port could return somebody else's statistics.
    private func checkControllerPort(_ port: UInt16) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ServiceError("无法检查控制器端口。") }
        defer { close(fd) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        let length = socklen_t(address.sin_len)
        let result = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        guard result == 0 else { throw ServiceError("控制器端口 \(port) 不可用，请检查是否已被占用。") }
    }

    private func boot(_ profile: LocalProfile) async throws {
        try checkControllerPort(profile.controller.port)
        try write(profile.data, to: active)
        let job: [String: Any] = [
            "Label": label, "RunAtLoad": true, "KeepAlive": ["Crashed": true],
            "ThrottleInterval": 10, "WorkingDirectory": directory.path,
            "ProgramArguments": [executable.path, "run", "-c", active.path],
            "StandardErrorPath": log.path, "StandardOutPath": log.path, "Umask": 0o077,
        ]
        try write(PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0), to: plist)
        if !files.fileExists(atPath: log.path) { try write(Data(), to: log) }
        guard try launch(["bootstrap", domain, plist.path]) == 0 else {
            throw ServiceError("launchd 未能加载内核。请检查系统的后台项目权限。")
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(120))
            if (try? await profile.controller.read()) != nil { return }
        }
        throw ServiceError("内核没有就绪，请检查端口占用和日志。")
    }

    /// Validate first. Keep a copy of the last running profile until the new API responds.
    public func apply(trial: Data? = nil) async throws -> LocalProfile {
        let fd = try lock()
        defer {
            close(fd)
            busy = false
        }
        let previous = try current()
        if trial != nil && previous != nil { throw ServiceError("请先停止本机内核。") }
        let next = try validated(trial: trial)
        if next.controller.port != previous?.controller.port
            && previous?.ports.contains(next.controller.port) != true
        {
            try checkControllerPort(next.controller.port)
        }
        if previous != nil { try await unload() }
        do {
            try await boot(next)
            return next
        } catch {
            let cause = error.localizedDescription
            try await unload()
            if let previous {
                do { try await boot(previous) } catch {
                    try await unload()
                    try? files.removeItem(at: active)
                    throw ServiceError(cause + " 恢复旧配置也失败了，请查看日志。")
                }
                throw ServiceError(cause + " 已恢复之前的运行配置。")
            }
            try? files.removeItem(at: active)
            throw ServiceError(cause)
        }
    }
}
