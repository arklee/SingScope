import Foundation
import Monitor

/// Downloads and manages locally hosted Clash API dashboards under
/// ~/Library/Application Support/SingScope/ui/<dashboard>/.
public actor WebUIManager {
    public static let shared = WebUIManager()

    private let baseDirectory: URL
    private var uiDirectory: URL { baseDirectory.appending(path: "ui") }
    private var selectionFile: URL { uiDirectory.appending(path: ".selected") }

    public init(
        baseDirectory: URL = URL.applicationSupportDirectory.appending(path: "SingScope")
    ) {
        self.baseDirectory = baseDirectory
    }

    public static func activeRelativePath(in baseDirectory: URL) -> String? {
        guard let active = activeDashboard(in: baseDirectory) else { return nil }
        return "ui/\(active.rawValue)"
    }

    public static func activeDashboard(in baseDirectory: URL) -> WebDashboard? {
        let uiDir = baseDirectory.appending(path: "ui")
        let fm = FileManager.default
        let selectionURL = uiDir.appending(path: ".selected")
        if let raw = try? String(contentsOf: selectionURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
            let dash = WebDashboard(rawValue: raw),
            fm.fileExists(atPath: uiDir.appending(path: "\(dash.rawValue)/index.html").path)
        {
            return dash
        }
        return WebDashboard.allCases.first {
            fm.fileExists(atPath: uiDir.appending(path: "\($0.rawValue)/index.html").path)
        }
    }

    public func installedDashboards() -> Set<WebDashboard> {
        let fm = FileManager.default
        return Set(
            WebDashboard.allCases.filter {
                fm.fileExists(atPath: uiDirectory.appending(path: "\($0.rawValue)/index.html").path)
            })
    }

    public func selectedDashboard() -> WebDashboard? {
        Self.activeDashboard(in: baseDirectory)
    }

    public func select(_ dashboard: WebDashboard) throws {
        let target = uiDirectory.appending(path: "\(dashboard.rawValue)/index.html")
        guard FileManager.default.fileExists(atPath: target.path) else {
            throw TunnelError("请先下载 \(dashboard.title)。")
        }
        try ensureUIDirectory()
        try Data(dashboard.rawValue.utf8).write(to: selectionFile, options: [.atomic])
    }

    public func remove(_ dashboard: WebDashboard) throws {
        let fm = FileManager.default
        let dir = uiDirectory.appending(path: dashboard.rawValue)
        if fm.fileExists(atPath: dir.path) {
            try fm.removeItem(at: dir)
        }
        let currentRaw = try? String(contentsOf: selectionFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if currentRaw == dashboard.rawValue {
            try? fm.removeItem(at: selectionFile)
            if let next = WebDashboard.allCases.first(where: {
                fm.fileExists(atPath: uiDirectory.appending(path: "\($0.rawValue)/index.html").path)
            }) {
                try? Data(next.rawValue.utf8).write(to: selectionFile, options: [.atomic])
            }
        }
    }

    public func download(_ dashboard: WebDashboard, proxyPort: UInt16?) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        if let proxyPort {
            config.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: 1,
                kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
                kCFNetworkProxiesHTTPPort as String: Int(proxyPort),
                kCFNetworkProxiesHTTPSEnable as String: 1,
                kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
                kCFNetworkProxiesHTTPSPort as String: Int(proxyPort),
            ]
        }
        let session = URLSession(configuration: config)
        let (tempZip, response) = try await session.download(from: dashboard.downloadURL)
        defer { try? FileManager.default.removeItem(at: tempZip) }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw TunnelError("下载 \(dashboard.title) 失败（HTTP \(http.statusCode)）。")
        }

        try ensureUIDirectory()
        let staging = uiDirectory.appending(path: ".stage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        try extractZip(tempZip, to: staging)

        guard let contentDir = Self.locateIndexDirectory(in: staging) else {
            throw TunnelError("解压后未找到 index.html，压缩包格式可能已变化。")
        }

        let target = uiDirectory.appending(path: dashboard.rawValue)
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
        try FileManager.default.moveItem(at: contentDir, to: target)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)

        if selectedDashboard() == nil || !FileManager.default.fileExists(atPath: selectionFile.path) {
            try Data(dashboard.rawValue.utf8).write(to: selectionFile, options: [.atomic])
        }
    }

    private func ensureUIDirectory() throws {
        try FileManager.default.createDirectory(
            at: uiDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755])
    }

    private func extractZip(_ zipURL: URL, to destination: URL) throws {
        let proc = Process()
        let errPipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-xk", zipURL.path, destination.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        try proc.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let detail = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw TunnelError(detail.isEmpty ? "解压 Web 面板失败。" : detail)
        }
    }

    /// Finds the directory containing index.html at root or one subdirectory level deep.
    public static func locateIndexDirectory(in root: URL) -> URL? {
        let fm = FileManager.default
        if fm.fileExists(atPath: root.appending(path: "index.html").path) {
            return root
        }
        guard
            let children = try? fm.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return nil }
        for child in children {
            let isDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            if isDir, fm.fileExists(atPath: child.appending(path: "index.html").path) {
                return child
            }
        }
        return nil
    }
}
