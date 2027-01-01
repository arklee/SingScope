import CryptoKit
import Darwin
import Foundation
import Security

public enum HelperStatus: Equatable, Sendable {
    case notInstalled
    case outdated
    case ready

    public var label: String {
        switch self {
        case .notInstalled: "未安装"
        case .outdated: "需更新"
        case .ready: "已安装"
        }
    }
}

public enum HelperInstaller {
    private static let daemonPath = "/Library/PrivilegedHelperTools/\(TunnelID.service)/TunnelDaemon"

    /// Returns either "leaf-<sha1>" (when signed with a certificate) or "<cdhash>" (when ad-hoc signed).
    public static func appSigningDigest(for bundleURL: URL = Bundle.main.bundleURL) -> String? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &staticCode) == errSecSuccess,
            let staticCode
        else { return nil }

        var infoCF: CFDictionary?
        guard
            SecCodeCopySigningInformation(
                staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
            let info = infoCF as? [String: Any]
        else { return nil }

        if let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
            let leaf = certs.first
        {
            let der = SecCertificateCopyData(leaf) as Data
            let sha1 = Insecure.SHA1.hash(data: der).map { String(format: "%02x", $0) }.joined()
            return "leaf-" + sha1
        }

        if let unique = info[kSecCodeInfoUnique as String] as? Data, unique.count == 20 {
            return unique.map { String(format: "%02x", $0) }.joined()
        }
        return nil
    }

    public static func evaluateStatus(
        plistData: Data?,
        expectedUID: uid_t,
        expectedDigest: String?,
        binariesPresent: Bool
    ) -> HelperStatus {
        guard let plistData else { return .notInstalled }
        guard binariesPresent,
            let expectedDigest,
            let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil)
                as? [String: Any],
            let environment = plist["EnvironmentVariables"] as? [String: String],
            environment["SINGSCOPE_HELPER_PROTOCOL"] == "3",
            let args = plist["ProgramArguments"] as? [String],
            args.count == 3,
            args[0] == daemonPath,
            args[1] == String(expectedUID),
            args[2].lowercased() == expectedDigest.lowercased()
        else {
            return .outdated
        }
        return .ready
    }

    public static func currentStatus(bundleURL: URL = Bundle.main.bundleURL) -> HelperStatus {
        let fm = FileManager.default
        let plistData = try? Data(contentsOf: URL(fileURLWithPath: TunnelID.plist))
        let binariesPresent = fm.fileExists(atPath: daemonPath) && fm.fileExists(atPath: TunnelID.core)
        return evaluateStatus(
            plistData: plistData,
            expectedUID: getuid(),
            expectedDigest: appSigningDigest(for: bundleURL),
            binariesPresent: binariesPresent)
    }

    public static func install(bundleURL: URL = Bundle.main.bundleURL) async throws {
        let uid = getuid()
        guard uid >= 501 else { throw TunnelError("不支持使用系统账户安装 TUN 后台助手。") }
        guard let digest = appSigningDigest(for: bundleURL) else {
            throw TunnelError("无法读取当前应用的签名信息。")
        }
        let script = bundleURL.appending(path: "Contents/Resources/helper-ctl.sh")
        let helpers = bundleURL.appending(path: "Contents/Helpers")
        let fm = FileManager.default
        guard fm.fileExists(atPath: script.path),
            fm.fileExists(atPath: helpers.appending(path: "TunnelDaemon").path),
            fm.fileExists(atPath: helpers.appending(path: "sing-box").path)
        else {
            throw TunnelError("应用内缺少 TUN 后台助手组件，请重新构建 SingScope.app。")
        }

        let cmd = "/bin/sh \(shellEscape(script.path)) install \(uid) \(shellEscape(digest))"
        try await runPrivileged(cmd, prompt: "SingScope 需要管理员权限来安装或更新 TUN 后台助手。")
    }

    public static func uninstall(bundleURL: URL = Bundle.main.bundleURL) async throws {
        let script = bundleURL.appending(path: "Contents/Resources/helper-ctl.sh")
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw TunnelError("应用内缺少 helper-ctl.sh 脚本。")
        }
        let cmd = "/bin/sh \(shellEscape(script.path)) uninstall"
        try await runPrivileged(cmd, prompt: "SingScope 需要管理员权限来卸载并清理 TUN 后台助手。")
    }

    public static func shellEscape(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func appleScriptStringLiteral(_ value: String) -> String {
        let escaped =
            value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static func runPrivileged(_ command: String, prompt: String) async throws {
        let script =
            "do shell script \(appleScriptStringLiteral(command)) with administrator privileges with prompt \(appleScriptStringLiteral(prompt))"
        try await Task.detached {
            let proc = Process()
            let errPipe = Pipe()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", script]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = errPipe
            try proc.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                let message = String(decoding: errData, as: UTF8.self).trimmingCharacters(
                    in: .whitespacesAndNewlines)
                if message.contains("(-128)") || message.localizedCaseInsensitiveContains("User canceled") {
                    throw CancellationError()
                }
                throw TunnelError(message.isEmpty ? "管理员授权操作失败。" : message)
            }
        }.value
    }
}
