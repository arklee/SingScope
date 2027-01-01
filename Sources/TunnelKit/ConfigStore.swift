import Darwin
import Foundation

/// Single-file config store for ~/Library/Application Support/SingScope/config.json.
/// Syntax validation is always delegated to `sing-box check`.
public actor ConfigStore {
    public static let shared = ConfigStore(
        directory: URL.applicationSupportDirectory.appending(path: "SingScope"),
        binary: Bundle.main.bundleURL.appending(path: "Contents/Helpers/sing-box"))

    package nonisolated let directory: URL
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
        public let exists: Bool
        public let canRestore: Bool
    }

    public func status() -> Status {
        let fm = FileManager.default
        return Status(
            exists: fm.fileExists(atPath: file.path),
            canRestore: fm.fileExists(atPath: previous.path))
    }

    private func read(_ url: URL) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw TunnelError("无法打开配置文件，请选择可读取的本地 JSON 文件。") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_size <= TunnelProfile.limit
        else { throw TunnelError("配置必须是普通文件，最大 8 MB。") }
        let data = handle.readData(ofLength: TunnelProfile.limit + 1)
        guard data.count <= TunnelProfile.limit else { throw TunnelError("配置超过 8 MB。") }
        return data
    }

    private func existing() throws -> Data? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try read(file)
    }

    private func ensureDirectory() throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let attributes = try fm.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
            (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid()
        else { throw TunnelError("请检查配置目录的所有者和类型。") }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    private func write(_ data: Data, to target: URL, replace: Bool) throws {
        try ensureDirectory()
        let fm = FileManager.default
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

    public func checked(options: TunnelProfile.RuntimeOptions) throws -> (
        raw: Data, plan: TunnelProfile.Prepared
    ) {
        guard let data = try existing() else { throw TunnelError("请先导入或创建 config.json。") }
        let plan = try verify(data, options: options)
        return (data, plan)
    }

    private func verify(_ data: Data, options: TunnelProfile.RuntimeOptions) throws
        -> TunnelProfile.Prepared
    {
        let plan = try TunnelProfile.prepare(data, options: options)
        try ensureDirectory()
        try CoreCheck.validate(plan.config, binary: binary, directory: directory)
        return plan
    }

    public func preview(source: URL?, options: TunnelProfile.RuntimeOptions) throws -> Candidate {
        let original = try existing()
        let incoming = try read(source ?? previous)
        let plan = try verify(incoming, options: options)
        let modeNote =
            plan.tunEnabled ? "已通过 sing-box 检查（含 TUN 与本机代理）" : "已通过 sing-box 检查（本机代理 \(plan.mixedPort)）"
        let summary = source == nil ? "恢复 config.previous.json · \(modeNote)" : "导入配置 · \(modeNote)"
        return Candidate(
            summary: summary,
            restoring: source == nil,
            original: original,
            replacement: incoming)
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
