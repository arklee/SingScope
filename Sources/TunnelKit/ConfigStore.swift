import Darwin
import Foundation

/// Only config.json is active. Imports never write a rendered runtime configuration.
public actor ConfigStore {
    public static let shared = ConfigStore(
        directory: URL.applicationSupportDirectory.appending(path: "SingScope"),
        binary: Bundle.main.bundleURL.appending(path: "Contents/Helpers/sing-box"))

    private let directory: URL
    private let binary: URL
    private var file: URL { directory.appending(path: "config.json") }
    private var previous: URL { directory.appending(path: "config.previous.json") }

    public init(directory: URL, binary: URL) {
        self.directory = directory
        self.binary = binary
    }

    public struct Candidate: Identifiable, Sendable {
        public let id = UUID()
        public let summary: String
        public let restoring: Bool
        fileprivate let original: Data?
        fileprivate let replacement: Data
        public var replacing: Bool { original != nil }
    }

    public struct Status: Sendable {
        public let summary: String?
        public let canRestore: Bool
        public let exists: Bool
    }

    // Never overwrite a previous migration or infer that an old mixed proxy
    // config should become the TUN policy. Same-volume renames are atomic.
    public func migrate() throws {
        let fm = FileManager.default
        let old = directory.appending(path: "tun.json")
        let backup = directory.appending(path: "tun.previous.json")
        if fm.fileExists(atPath: directory.appending(path: "active.json").path) {
            let legacy = Process()
            legacy.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            legacy.arguments = ["print", "gui/\(getuid())/local.arkli.SingScope.core"]
            legacy.standardOutput = FileHandle.nullDevice
            legacy.standardError = FileHandle.nullDevice
            try legacy.run()
            legacy.waitUntilExit()
            if legacy.terminationStatus == 0 {
                throw TunnelError("旧版 SingScope 的本机代理仍在运行。请先用旧版停止它，再刷新状态。")
            }
        }
        guard fm.fileExists(atPath: old.path) else { return }
        _ = try read(old)
        func move(_ from: URL, _ to: URL) throws {
            guard renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 else {
                throw TunnelError("迁移失败，已有同名文件或目录不可写。请检查配置目录。")
            }
        }
        let legacy = directory.appending(path: "config.legacy.json")
        if fm.fileExists(atPath: file.path), fm.fileExists(atPath: legacy.path) {
            throw TunnelError("已有 config.legacy.json，请先移走备份再刷新状态。")
        }
        if fm.fileExists(atPath: backup.path), !fm.fileExists(atPath: previous.path) {
            try move(backup, previous)
        }
        if fm.fileExists(atPath: file.path) {
            try move(file, legacy)
        }
        try move(old, file)
    }

    private func read(_ url: URL) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw TunnelError("无法打开配置文件，请选择可读取的本地 JSON 文件。") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= TunnelProfile.limit
        else { throw TunnelError("配置必须是普通文件，最大 8 MB。") }
        let data = handle.readData(ofLength: TunnelProfile.limit + 1)
        guard data.count <= TunnelProfile.limit else { throw TunnelError("配置超过 8 MB。") }
        return data
    }

    private func existing() throws -> Data? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try read(file)
    }

    public func status() -> Status {
        let summary = try? TunnelProfile.prepare(read(file), secret: "preview").summary
        return Status(
            summary: summary, canRestore: FileManager.default.fileExists(atPath: previous.path),
            exists: FileManager.default.fileExists(atPath: file.path))
    }

    private func write(_ data: Data, to target: URL, replace: Bool) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let attributes = try fm.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
            (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid()
        else { throw TunnelError("请检查配置目录的所有者和类型。") }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let temp = directory.appending(path: ".import-" + UUID().uuidString)
        let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw TunnelError("无法写入临时配置。") }
        defer { try? fm.removeItem(at: temp) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard renamex_np(temp.path, target.path, replace ? 0 : UInt32(RENAME_EXCL)) == 0 else {
            throw TunnelError("配置保存失败，请检查文件权限或重新预览。")
        }
    }

    public func editableFile() throws -> URL {
        if try existing() == nil { try write(TunnelProfile.example, to: file, replace: false) }
        return file
    }

    public func checked() throws -> (raw: Data, plan: TunnelProfile.Prepared) {
        guard let data = try existing() else { throw TunnelError("请先导入或创建配置。") }
        return (data, try verify(data))
    }

    private func verify(_ data: Data) throws -> TunnelProfile.Prepared {
        let plan = try TunnelProfile.prepare(data, secret: UUID().uuidString)
        try CoreCheck.validate(plan.config, binary: binary, directory: directory)
        return plan
    }

    public func preview(source: URL?) throws -> Candidate {
        let original = try existing()
        let incoming = try read(source ?? previous)
        let (_, ignored) = try TunnelProfile.source(incoming)
        let plan = try verify(incoming)
        var lines = [plan.summary]
        if !ignored.isEmpty { lines.append("保留原文，运行时由应用接管 " + ignored.joined(separator: "、")) }
        if plan.insecureTLS { lines.append("注意：有出站关闭了 TLS 证书校验。") }
        if let original, let old = try? TunnelProfile.prepare(original, secret: "preview") {
            lines.append("当前配置 · " + old.summary)
        }
        return Candidate(
            summary: lines.joined(separator: "\n"), restoring: source == nil,
            original: original, replacement: incoming)
    }

    public func save(_ candidate: Candidate) throws {
        guard try existing() == candidate.original else {
            throw TunnelError("预览后本机配置已更改，请重新导入。")
        }
        guard candidate.original != candidate.replacement else { return }
        if let original = candidate.original { try write(original, to: previous, replace: true) }
        try write(candidate.replacement, to: file, replace: candidate.replacing)
    }
}
