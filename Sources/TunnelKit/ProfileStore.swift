import Darwin
import Foundation

/// A single editable source for both managed modes. Never runs a proxy.
public actor ProfileStore {
    public static let shared = ProfileStore(
        directory: URL.applicationSupportDirectory.appending(path: "SingScope"),
        binary: Bundle.main.bundleURL.appending(path: "Contents/Helpers/sing-box"))

    private let directory: URL
    private let binary: URL
    private var file: URL { directory.appending(path: "tun.json") }
    private var previous: URL { directory.appending(path: "tun.previous.json") }

    init(directory: URL, binary: URL) {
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
        public let summary: String
        public let canRestore: Bool
    }

    private func read(_ url: URL) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw TunnelError("无法打开配置文件，请选择可读取的本地 JSON 文件。") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= TunnelProfile.limit
        else { throw TunnelError("配置必须是普通文件，最大 128 KB。") }
        let data = handle.readData(ofLength: TunnelProfile.limit + 1)
        guard data.count <= TunnelProfile.limit else { throw TunnelError("配置超过 128 KB。") }
        return data
    }

    private func existing() throws -> Data? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try read(file)
    }

    public func status() -> Status {
        let summary: String
        do {
            if let raw = try existing() {
                summary = try TunnelProfile.prepare(raw, secret: "preview").summary
            } else {
                summary = "尚未导入 · 可选择 JSON 或编辑直连示例"
            }
        } catch {
            summary = "配置无法解析，请点「检查」查看原因"
        }
        return Status(summary: summary, canRestore: FileManager.default.fileExists(atPath: previous.path))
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
        let data = try read(editableFile())
        return (data, try verify(data))
    }

    private func verify(_ data: Data) throws -> TunnelProfile.Prepared {
        let plan = try TunnelProfile.prepare(data, secret: UUID().uuidString)
        try CoreCheck.validate(plan.config, binary: binary)
        try CoreCheck.validate(plan.localTrial(), binary: binary)
        return plan
    }

    // Strip only the parts managed by the app, and list every omission before
    // confirmation. Reject unsupported policy fields instead of losing rules.
    static func normalize(_ data: Data) throws -> (Data, [String]) {
        guard data.count <= TunnelProfile.limit,
            var root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw TunnelError("请选择标准 JSON 配置文件，最大 128 KB。") }
        var ignored: [String] = []
        if root.removeValue(forKey: "inbounds") != nil { ignored.append("inbounds") }
        if let raw = root["experimental"] {
            guard let exp = raw as? [String: Any], exp.keys.allSatisfy({ $0 == "clash_api" }) else {
                throw TunnelError("experimental 仅支持由应用接管的 clash_api，请先移除其他选项。")
            }
            root.removeValue(forKey: "experimental")
            if !exp.isEmpty { ignored.append("experimental.clash_api") }
        }
        if var route = root["route"] as? [String: Any],
            route.removeValue(forKey: "auto_detect_interface") != nil
        {
            root["route"] = route
            ignored.append("route.auto_detect_interface")
        }
        if ignored.isEmpty { return (data, []) }
        return (
            try JSONSerialization.data(
                withJSONObject: root, options: [.prettyPrinted, .withoutEscapingSlashes]), ignored
        )
    }

    public func preview(source: URL?) throws -> Candidate {
        let original = try existing()
        let incoming = try read(source ?? previous)
        let (replacement, ignored) = try Self.normalize(incoming)
        let plan = try verify(replacement)
        var lines = [plan.summary]
        if !ignored.isEmpty { lines.append("由应用生成，不导入 " + ignored.joined(separator: "、")) }
        if plan.probe != nil { lines.append("已配置 HTTPS 探测，失败时会直连探测站点。") }
        if plan.insecureTLS { lines.append("注意：有出站关闭了 TLS 证书校验。") }
        if let original, let old = try? TunnelProfile.prepare(original, secret: "preview") {
            lines.append("当前配置 · " + old.summary)
        }
        return Candidate(
            summary: lines.joined(separator: "\n"), restoring: source == nil,
            original: original, replacement: replacement)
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
