import Foundation
import SystemConfiguration

/// Keep system mutations injectable. Only use the active physical service, never a guessed interface.
struct NetworkSettings: Sendable {
    let run: @Sendable ([String]) throws -> String
    let primary: @Sendable () throws -> String
    let flush: @Sendable () -> Void

    static let live = NetworkSettings(
        run: { try execute("/usr/sbin/networksetup", $0) },
        primary: {
            let order = try execute("/usr/sbin/networksetup", ["-listnetworkserviceorder"])
            for family in ["IPv4", "IPv6"] {
                if let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/\(family)" as CFString)
                    as? [String: Any],
                    let device = global["PrimaryInterface"] as? String,
                    !["lo", "utun", "tun", "ipsec", "ppp"].contains(where: device.hasPrefix),
                    let service = SystemProxyManager.serviceName(forDevice: device, from: order)
                {
                    return service
                }
            }
            throw TunnelError("等待可用的物理网络服务。")
        },
        flush: {
            _ = try? execute("/usr/bin/dscacheutil", ["-flushcache"])
            _ = try? execute("/usr/bin/killall", ["-HUP", "mDNSResponder"])
        })

    static func execute(_ binary: String, _ args: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = args
        process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        DispatchQueue.global().asyncAfter(deadline: .now() + 4) { [weak process] in
            if let process, process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let result = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0, !result.contains("** Error:") else {
            throw TunnelError("网络设置操作失败（\(args.first ?? binary)），请检查网络服务并重试。")
        }
        return result
    }
}

/// A failed write prevents takeover. Failed restoration keeps the original record for retry.
struct NetworkBackup<Value: Codable & Sendable>: Sendable {
    let url: URL

    func load() throws -> Value? {
        do { return try JSONDecoder().decode(Value.self, from: Data(contentsOf: url)) } catch CocoaError
            .fileReadNoSuchFile
        { return nil } catch { throw TunnelError("无法读取 \(url.lastPathComponent)，已保留备份。") }
    }

    func save(_ value: Value) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func clear() throws {
        do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile { return }
    }
}
