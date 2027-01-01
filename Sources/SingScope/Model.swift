import AppKit
import Monitor
import SwiftUI
import TunnelKit
import UniformTypeIdentifiers

enum CorePhase: Equatable {
    case loading, missing, ready, starting, running, stopping

    var active: Bool { self == .running }
    var busy: Bool { self == .starting || self == .stopping || self == .loading }

    var label: String {
        switch self {
        case .loading: "读取中"
        case .missing: "尚未配置"
        case .ready: "已停止"
        case .starting: "启动中"
        case .running: "运行中"
        case .stopping: "停止中"
        }
    }

    var primaryTitle: String {
        switch self {
        case .missing: "导入配置…"
        case .ready: "启动"
        case .running: "停止"
        case .starting: "启动中…"
        case .stopping: "停止中…"
        case .loading: "读取中…"
        }
    }
}

enum PreviewPreset {
    case running, idle, empty
}

@MainActor final class Model: ObservableObject {
    private enum PrefKey {
        static let tun = "singscope.tunEnabled"
        static let proxy = "singscope.systemProxyEnabled"
        static let dashboard = "singscope.webDashboard"
    }

    @Published var phase = CorePhase.loading { didSet { changed?() } }
    @Published var tunEnabled: Bool {
        didSet {
            defaults.set(tunEnabled, forKey: PrefKey.tun)
            changed?()
        }
    }
    @Published var systemProxyEnabled: Bool {
        didSet {
            defaults.set(systemProxyEnabled, forKey: PrefKey.proxy)
            changed?()
        }
    }
    @Published var selectedDashboard: WebDashboard {
        didSet {
            defaults.set(selectedDashboard.rawValue, forKey: PrefKey.dashboard)
            changed?()
        }
    }
    @Published var activeSystemProxyService: String?
    @Published var activeControllerPort: UInt16 = TunnelProfile.port
    @Published var activeMixedPort: UInt16 = TunnelProfile.defaultMixedPort
    @Published var runningWithTUN = false
    @Published var helperStatus: HelperStatus = .notInstalled
    @Published var helperBusy = false
    @Published var hasConfig = false
    @Published var canRestore = false
    @Published var hasUserExternalUI = false

    var helperReady: Bool { helperStatus == .ready }

    @Published var frame: Frame?
    @Published var points: [Rate] = []
    @Published var message: String?
    @Published var error: String? { didSet { changed?() } }
    @Published var logs: String?
    @Published var searchRequest = 0

    var changed: (() -> Void)?
    var reveal: (() -> Void)?

    private let store: ConfigStore
    private let localCore: LocalCore
    private let systemProxy: SystemProxyManager
    private let helperStatusProvider: () -> HelperStatus
    private let send: (TunnelCommand) async throws -> String
    private let defaults: UserDefaults

    private var controller: Controller?
    private var controllerSecret = ""
    private var monitorTask: Task<Void, Never>?
    private var meter = Meter()
    private(set) var rate: Rate? { didSet { changed?() } }
    private var revision = 0
    private var syncing = false
    private var refreshAgain = false

    var visible = false {
        didSet { if visible != oldValue { startMonitoring() } }
    }

    var directory: URL { URL.applicationSupportDirectory.appending(path: "SingScope") }

    var modeBadge: String {
        guard phase == .running else { return phase.label }
        switch (activeSystemProxyService != nil, runningWithTUN) {
        case (true, true): return "系统代理 · TUN"
        case (false, true): return "TUN"
        case (true, false): return "系统代理"
        case (false, false): return "仅内核"
        }
    }

    init(
        store: ConfigStore = .shared,
        localCore: LocalCore = LocalCore(),
        systemProxy: SystemProxyManager = SystemProxyManager(),
        helperStatusProvider: @escaping () -> HelperStatus = { HelperInstaller.currentStatus() },
        send: @escaping (TunnelCommand) async throws -> String = { try await TunnelClient.send($0) },
        defaults: UserDefaults = .standard
    ) {
        self.store = store
        self.localCore = localCore
        self.systemProxy = systemProxy
        self.helperStatusProvider = helperStatusProvider
        self.send = send
        self.defaults = defaults
        self.tunEnabled = defaults.object(forKey: PrefKey.tun) as? Bool ?? false
        self.systemProxyEnabled = defaults.object(forKey: PrefKey.proxy) as? Bool ?? true
        let savedDash = defaults.string(forKey: PrefKey.dashboard).flatMap(WebDashboard.init(rawValue:))
        self.selectedDashboard = savedDash ?? .zashboard
        Task { [weak self] in
            guard let core = self?.localCore else { return }
            await core.setExitHandler { [weak self] reason in
                Task { @MainActor in
                    await self?.handleLocalUnexpectedExit(reason)
                }
            }
        }
    }

    // MARK: - Refresh & Lifecycle

    func refresh() async {
        guard phase != .starting, phase != .stopping else { return }
        if syncing {
            refreshAgain = true
            return
        }
        syncing = true
        defer {
            syncing = false
            if refreshAgain {
                refreshAgain = false
                Task { await refresh() }
            }
        }

        let ticket = revision
        let status = await store.status()
        let currentHelper = helperStatusProvider()
        guard revision == ticket else { return }

        hasConfig = status.exists
        canRestore = status.canRestore
        helperStatus = currentHelper

        // Only talk to the XPC daemon when the installed helper matches this app build.
        if currentHelper == .ready {
            if let daemonSession = try? await send(.status),
                let parsed = parseSession(daemonSession)
            {
                guard revision == ticket else { return }
                runningWithTUN = true
                activeControllerPort = parsed.port
                attach(Controller(port: parsed.port, secret: parsed.secret), secret: parsed.secret)
                return
            }
        }

        // Check local non-TUN core
        if await localCore.isRunning {
            let localSecret = await localCore.activeSecret
            let localControllerPort = await localCore.activeControllerPort
            let localPort = await localCore.activeMixedPort
            guard revision == ticket else { return }
            runningWithTUN = false
            activeControllerPort = localControllerPort
            activeMixedPort = localPort
            attach(Controller(port: localControllerPort, secret: localSecret), secret: localSecret)
            return
        }

        guard revision == ticket else { return }
        detach()
        runningWithTUN = false
        activeSystemProxyService = await systemProxy.appliedService
        phase = status.exists ? .ready : .missing
    }

    func primary() {
        switch phase {
        case .running: stop()
        case .ready: start()
        case .missing: selectFile()
        default: break
        }
    }

    func start() {
        guard phase == .ready || phase == .running else { return }
        if tunEnabled && helperStatusProvider() != .ready {
            promptAndInstallHelper(andEnableTUN: true)
            return
        }
        revision += 1
        let wasRunning = phase == .running
        let wasTUN = runningWithTUN
        let targetTUN = tunEnabled
        let targetProxy = systemProxyEnabled
        phase = .starting
        error = nil
        message = nil

        Task {
            let options = TunnelProfile.RuntimeOptions(
                tunEnabled: targetTUN, mixedPort: TunnelProfile.defaultMixedPort, secret: UUID().uuidString)
            let raw: Data
            let plan: TunnelProfile.Prepared
            do {
                let result = try await store.checked(options: options)
                raw = result.raw
                plan = result.plan
            } catch {
                phase = wasRunning ? .running : (hasConfig ? .ready : .missing)
                fail(error.localizedDescription)
                return
            }

            do {
                if wasRunning {
                    try? await systemProxy.disable()
                    activeSystemProxyService = nil
                    if wasTUN {
                        _ = try? await send(.stop)
                    } else {
                        await localCore.stop()
                    }
                    detach()
                }

                let secret: String
                let controllerPort: UInt16
                let mixedPort: UInt16
                if targetTUN {
                    let session = try await send(.start(raw))
                    guard let parsed = parseSession(session) else {
                        throw TunnelError("TUN 服务未返回运行状态。")
                    }
                    controllerPort = parsed.port
                    secret = parsed.secret
                    mixedPort = plan.mixedPort
                    runningWithTUN = true
                } else {
                    let result = try await localCore.start(raw: raw, mixedPort: plan.mixedPort)
                    controllerPort = result.controllerPort
                    secret = result.secret
                    mixedPort = result.mixedPort
                    runningWithTUN = false
                }

                activeControllerPort = controllerPort
                activeMixedPort = mixedPort
                hasUserExternalUI = plan.hasUserExternalUI

                if targetProxy {
                    do {
                        activeSystemProxyService = try await systemProxy.enable(port: mixedPort)
                    } catch {
                        self.error = "内核已启动，但设置系统代理失败：\(error.localizedDescription)"
                    }
                } else {
                    activeSystemProxyService = nil
                }

                attach(Controller(port: controllerPort, secret: secret), secret: secret)
            } catch {
                runningWithTUN = false
                activeSystemProxyService = nil
                phase = hasConfig ? .ready : .missing
                fail(error.localizedDescription)
            }
        }
    }

    func stop(quit: Bool = false) {
        guard phase == .running else {
            if quit { NSApp.terminate(nil) }
            return
        }
        revision += 1
        let wasTUN = runningWithTUN
        phase = .stopping
        Task {
            do {
                try? await systemProxy.disable()
                activeSystemProxyService = nil
                if wasTUN {
                    _ = try await send(.stop)
                } else {
                    await localCore.stop()
                }
                detach()
                runningWithTUN = false
                error = nil
                message = nil
                phase = hasConfig ? .ready : .missing
                if quit { NSApp.terminate(nil) }
            } catch {
                phase = .running
                fail(error.localizedDescription)
            }
        }
    }

    func cleanupBeforeTerminate() async {
        try? await systemProxy.disable()
        activeSystemProxyService = nil
        if !runningWithTUN {
            await localCore.stop()
        }
    }

    // MARK: - Dual Independent Toggles

    func setSystemProxy(_ on: Bool) {
        guard on != systemProxyEnabled else { return }
        systemProxyEnabled = on
        guard phase == .running else { return }
        Task {
            do {
                if on {
                    activeSystemProxyService = try await systemProxy.enable(port: activeMixedPort)
                    message = "已开启系统代理（\(activeSystemProxyService ?? "127.0.0.1:\(activeMixedPort)")）"
                } else {
                    try await systemProxy.disable()
                    activeSystemProxyService = nil
                    message = "已关闭系统代理"
                }
            } catch {
                systemProxyEnabled = !on
                fail(error.localizedDescription)
            }
        }
    }

    func setTUN(_ on: Bool) {
        let currentHelper = helperStatusProvider()
        helperStatus = currentHelper
        if on && currentHelper != .ready {
            promptAndInstallHelper(andEnableTUN: true)
            return
        }
        guard on != tunEnabled else { return }
        tunEnabled = on
        if phase == .running {
            start()
        }
    }

    // MARK: - In-App TUN Helper Management

    func promptAndInstallHelper(andEnableTUN: Bool = false) {
        let current = helperStatusProvider()
        helperStatus = current
        let alert = NSAlert()
        if current == .outdated {
            alert.messageText = "TUN 后台助手需要更新"
            alert.informativeText = "当前应用版本或签名与已安装的助手不一致。输入管理员密码或使用 Touch ID 即可更新，仅需授权一次。"
            alert.addButton(withTitle: andEnableTUN ? "更新并启用 TUN" : "更新助手")
        } else {
            alert.messageText = "需要安装 TUN 后台助手"
            alert.informativeText = "启用 TUN 模式需要修改系统虚拟网卡与路由表。安装后台助手后，后续开关 TUN 无需再输入密码。"
            alert.addButton(withTitle: andEnableTUN ? "安装并启用 TUN" : "安装助手")
        }
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        installHelper(andEnableTUN: andEnableTUN)
    }

    func installHelper(andEnableTUN: Bool = false) {
        guard !helperBusy else { return }
        helperBusy = true
        error = nil
        Task {
            defer { helperBusy = false }
            do {
                try await HelperInstaller.install()
                helperStatus = helperStatusProvider()
                message = "TUN 后台助手已就绪"
                if andEnableTUN {
                    tunEnabled = true
                    if phase == .running {
                        start()
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    func uninstallHelper() {
        guard !helperBusy else { return }
        let alert = NSAlert()
        alert.messageText = "卸载 TUN 后台助手？"
        alert.informativeText = "将停止 TUN 服务并彻底清理 /Library 下的助手文件，保留你的 config.json 配置。"
        alert.addButton(withTitle: "卸载")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        helperBusy = true
        error = nil
        Task {
            defer { helperBusy = false }
            do {
                if phase == .running && runningWithTUN {
                    try? await systemProxy.disable()
                    activeSystemProxyService = nil
                    _ = try? await send(.stop)
                    detach()
                    runningWithTUN = false
                    phase = hasConfig ? .ready : .missing
                }
                try await HelperInstaller.uninstall()
                helperStatus = helperStatusProvider()
                tunEnabled = false
                message = "TUN 后台助手已彻底卸载"
            } catch is CancellationError {
                return
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    // MARK: - Web Dashboard

    func openWebDashboard(_ kind: WebDashboard? = nil) {
        if let kind { selectedDashboard = kind }
        guard phase == .running, !controllerSecret.isEmpty else {
            message = "启动 SingScope 后即可打开 \(selectedDashboard.title)"
            return
        }
        if selectedDashboard == .local && !hasUserExternalUI {
            fail("当前 config.json 未配置 experimental.clash_api.external_ui，请先切换到 Zashboard / Metacubexd / Yacd。")
            return
        }
        guard let url = selectedDashboard.url(port: activeControllerPort, secret: controllerSecret) else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Connection / Config / Logs

    func connection(_ id: String? = nil) {
        guard let controller, phase == .running else { return }
        Task {
            do {
                if let id {
                    try await controller.closeConnection(id)
                } else if !(await controller.resetConnections()) {
                    throw TunnelError("重置连接失败。")
                }
            } catch { fail(error.localizedDescription) }
        }
    }

    func showLogs() {
        reveal?()
        Task {
            do {
                let text: String
                if runningWithTUN || (phase != .running && helperStatusProvider() == .ready) {
                    text = try await send(.recentLog)
                } else {
                    text = await localCore.recentLog()
                }
                logs = text.isEmpty ? "暂无内核输出" : text
            } catch { fail(error.localizedDescription) }
        }
    }

    func edit() {
        Task {
            do {
                let file = try await store.editableFile()
                if !NSWorkspace.shared.open(file) { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                await refresh()
            } catch { fail(error.localizedDescription) }
        }
    }

    func check() {
        reveal?()
        Task {
            do {
                let opts = TunnelProfile.RuntimeOptions(
                    tunEnabled: tunEnabled, mixedPort: TunnelProfile.defaultMixedPort, secret: UUID().uuidString)
                let result = try await store.checked(options: opts)
                error = nil
                message = result.plan.tunEnabled
                    ? "sing-box 检查通过（TUN + 本机代理 \(result.plan.mixedPort)）"
                    : "sing-box 检查通过（本机代理 \(result.plan.mixedPort)）"
                await refresh()
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    func selectFile() {
        reveal?()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json, UTType(filenameExtension: "jsonc") ?? .plainText]
        panel.prompt = "导入"
        if panel.runModal() == .OK, let url = panel.url { replace(with: url) }
    }

    func replace(with source: URL?) {
        reveal?()
        Task {
            do {
                let opts = TunnelProfile.RuntimeOptions(
                    tunEnabled: tunEnabled, mixedPort: TunnelProfile.defaultMixedPort, secret: UUID().uuidString)
                let candidate = try await store.preview(source: source, options: opts)
                let alert = NSAlert()
                alert.messageText = candidate.restoring ? "恢复上一版配置？" : "导入配置？"
                alert.informativeText = candidate.summary + (candidate.replacing ? "\n当前配置将自动备份。" : "")
                alert.addButton(withTitle: candidate.restoring ? "恢复" : "导入")
                alert.addButton(withTitle: "取消")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                try await store.save(candidate)
                error = nil
                message = phase == .running ? "配置已保存，重启后生效" : "配置已保存"
                await refresh()
            } catch { fail(error.localizedDescription) }
        }
    }

    // MARK: - Monitoring

    func attach(_ api: Controller, secret: String) {
        controllerSecret = secret
        if api == controller && phase == .running { return }
        detach()
        controller = api
        controllerSecret = secret
        phase = .running
        startMonitoring()
    }

    func detach() {
        monitorTask?.cancel()
        monitorTask = nil
        controller = nil
        controllerSecret = ""
        rate = nil
        frame = nil
        points = []
        meter = Meter()
    }

    private func handleLocalUnexpectedExit(_ reason: String) async {
        guard !runningWithTUN, phase == .running else { return }
        try? await systemProxy.disable()
        activeSystemProxyService = nil
        detach()
        phase = hasConfig ? .ready : .missing
        fail(reason)
    }

    private func parseSession(_ value: String) -> (port: UInt16, secret: String)? {
        guard !value.isEmpty else { return nil }
        let parts = value.split(separator: ":", maxSplits: 1)
        if parts.count == 2, let port = UInt16(parts[0]), !parts[1].isEmpty {
            return (port, String(parts[1]))
        }
        return (TunnelProfile.port, value)
    }

    private func fail(_ text: String) {
        error = text
        reveal?()
    }

    private func startMonitoring() {
        monitorTask?.cancel()
        guard let api = controller else { return }
        meter = Meter()
        frame = nil
        points = []
        monitorTask = Task {
            while !Task.isCancelled {
                do {
                    if !visible {
                        try await api.traffic { [weak self] tick in
                            await self?.received(tick) ?? false
                        }
                        return
                    }
                    let snapshot = try await api.read()
                    try Task.checkCancellation()
                    accept(snapshot, time: ProcessInfo.processInfo.systemUptime)
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    guard !Task.isCancelled else { return }
                    frame = nil
                    rate = nil
                    meter = Meter()
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }

    @discardableResult private func received(_ tick: Rate) -> Bool {
        guard !Task.isCancelled else { return false }
        rate = tick
        return true
    }

    private func accept(_ snapshot: Snapshot, time: Double) {
        let result = meter.sample(snapshot, at: time)
        frame = result
        received(result.rate)
        points.append(result.rate)
        if points.count > 60 { points.removeFirst() }
    }

    // MARK: - Preview Fixtures

    func preview(_ preset: PreviewPreset) {
        switch preset {
        case .running:
            hasConfig = true
            canRestore = true
            helperStatus = .ready
            tunEnabled = true
            runningWithTUN = true
            systemProxyEnabled = true
            activeSystemProxyService = "Wi-Fi"
            activeMixedPort = 7890
            phase = .running
            controllerSecret = "preview"
            for tick in 100...160 { accept(Demo.snapshot(tick), time: Double(tick)) }
        case .idle:
            hasConfig = true
            canRestore = true
            helperStatus = .ready
            tunEnabled = false
            runningWithTUN = false
            systemProxyEnabled = true
            activeMixedPort = 7890
            phase = .ready
        case .empty:
            hasConfig = false
            canRestore = false
            helperStatus = .notInstalled
            tunEnabled = false
            runningWithTUN = false
            systemProxyEnabled = true
            phase = .missing
        }
    }
}
