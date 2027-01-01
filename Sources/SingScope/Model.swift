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

enum MainTab: String, CaseIterable, Identifiable {
    case traffic
    case settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .traffic: "流量"
        case .settings: "设置"
        }
    }
}

enum PreviewPreset {
    case running, idle, settings, empty
}

@MainActor final class Model: ObservableObject {
    private enum PrefKey {
        static let autoConnect = "singscope.autoConnect"
        static let hideOnLaunch = "singscope.hideOnLaunch"
        static let barStyle = "singscope.barStyle"
        static let tun = "singscope.tunEnabled"
        static let proxy = "singscope.systemProxyEnabled"
    }

    @Published var autoConnect: Bool {
        didSet { if !isPreview { defaults.set(autoConnect, forKey: PrefKey.autoConnect) } }
    }
    @Published var hideOnLaunch: Bool {
        didSet { if !isPreview { defaults.set(hideOnLaunch, forKey: PrefKey.hideOnLaunch) } }
    }
    @Published var barStyle: MenuBarStyle {
        didSet {
            if !isPreview { defaults.set(barStyle.rawValue, forKey: PrefKey.barStyle) }
            changed?()
        }
    }
    @Published var showWebPanels = false
    @Published var selectedTab: MainTab = .traffic
    @Published var phase = CorePhase.loading { didSet { changed?() } }
    private var isPreview = false
    @Published var tunEnabled: Bool {
        didSet {
            if !isPreview { defaults.set(tunEnabled, forKey: PrefKey.tun) }
            changed?()
        }
    }
    @Published var systemProxyEnabled: Bool {
        didSet {
            if !isPreview { defaults.set(systemProxyEnabled, forKey: PrefKey.proxy) }
            changed?()
        }
    }
    @Published var activeSystemProxyService: String? { didSet { changed?() } }
    @Published var adjustingNetwork = false { didSet { changed?() } }
    @Published var networkStatus = "" { didSet { changed?() } }
    @Published var statusUnknown = false { didSet { changed?() } }
    var busy: Bool { phase.busy || adjustingNetwork || helperBusy }
    var proxyChecked: Bool {
        phase == .running ? activeSystemProxyService != nil : systemProxyEnabled
    }
    var tunChecked: Bool { phase == .running ? runningWithTUN : tunEnabled }
    private var networkTask: Task<Void, Never>?
    private let makeNetworkWatch: () -> NetworkWatch
    private var proxyRequested = false
    @Published var activeControllerPort: UInt16 = TunnelProfile.port
    @Published var activeMixedPort: UInt16 = TunnelProfile.defaultMixedPort
    @Published var runningWithTUN = false
    @Published var helperStatus: HelperStatus = .notInstalled
    @Published var helperBusy = false { didSet { changed?() } }
    @Published var hasConfig = false
    @Published var canRestore = false
    @Published var hasExternalUI = false

    @Published var installedDashboards: Set<WebDashboard> = []
    @Published var activeDashboard: WebDashboard?
    @Published var downloadingDashboard: WebDashboard?
    @Published var dashboardNeedsRestart = false

    @Published var frame: Frame?
    private var history = RateHistory()
    var points: [RateHistory.Point] { history.points }
    @Published var message: String?
    @Published var error: String? { didSet { changed?() } }
    @Published var logs: String?
    @Published var searchRequest = 0

    var helperReady: Bool { helperStatus == .ready }
    var changed: (() -> Void)?
    var reveal: (() -> Void)?

    private let store: ConfigStore
    private let localCore: LocalCore
    private let systemProxy: SystemProxyManager
    private let webUI: WebUIManager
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

    @Published var visible = false {
        didSet { if visible != oldValue { startMonitoring() } }
    }

    var directory: URL { store.directory }

    var startTitle: String {
        switch (proxyChecked, tunChecked) {
        case (true, true): "启动系统代理与 TUN"
        case (true, false): "启动系统代理"
        case (false, true): "启动 TUN"
        case (false, false): "启动本机代理"
        }
    }

    var shouldAutoConnect: Bool {
        autoConnect && phase == .ready && !busy && !statusUnknown && error == nil && (!tunEnabled || helperReady)
    }

    var shouldShowOnLaunch: Bool {
        !hideOnLaunch || phase == .missing || statusUnknown || error != nil
            || (autoConnect && phase != .running && !shouldAutoConnect)
    }

    var modeBadge: String {
        guard phase == .running else { return phase.label }
        if statusUnknown { return "助手状态待确认" }
        switch (activeSystemProxyService != nil, runningWithTUN) {
        case (true, true): return "系统代理 · TUN"
        case (false, true): return "TUN"
        case (true, false): return "系统代理"
        case (false, false): return "本机代理"
        }
    }

    init(
        store: ConfigStore = .shared,
        localCore: LocalCore = LocalCore(),
        systemProxy: SystemProxyManager = SystemProxyManager(),
        webUI: WebUIManager = .shared,
        helperStatusProvider: @escaping () -> HelperStatus = { HelperInstaller.currentStatus() },
        send: @escaping (TunnelCommand) async throws -> String = { try await TunnelClient.send($0) },
        makeNetworkWatch: @escaping () -> NetworkWatch = { NetworkWatch() },
        defaults: UserDefaults = .standard
    ) {
        self.makeNetworkWatch = makeNetworkWatch
        self.store = store
        self.localCore = localCore
        self.systemProxy = systemProxy
        self.webUI = webUI
        self.helperStatusProvider = helperStatusProvider
        self.send = send
        self.defaults = defaults
        autoConnect = defaults.bool(forKey: PrefKey.autoConnect)
        hideOnLaunch = defaults.bool(forKey: PrefKey.hideOnLaunch)
        barStyle = MenuBarStyle(rawValue: defaults.string(forKey: PrefKey.barStyle) ?? "") ?? .both
        self.tunEnabled = defaults.object(forKey: PrefKey.tun) as? Bool ?? false
        self.systemProxyEnabled = defaults.object(forKey: PrefKey.proxy) as? Bool ?? true
    }

    // MARK: - Refresh & Lifecycle

    func refresh() async {
        guard phase != .starting, phase != .stopping, !adjustingNetwork, !helperBusy else { return }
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
        let installedUI = await webUI.installedDashboards()
        let selectedUI = await webUI.selectedDashboard()
        guard revision == ticket else { return }

        hasConfig = status.exists
        canRestore = status.canRestore
        helperStatus = currentHelper
        installedDashboards = installedUI
        activeDashboard = selectedUI

        if currentHelper == .ready && (runningWithTUN || phase != .running) {
            do {
                let result = try await send(.status)
                guard revision == ticket else { return }
                statusUnknown = false
                if let parsed = parseSession(result) {
                    let newlyAttached = !runningWithTUN || controller == nil
                    runningWithTUN = true
                    tunEnabled = true
                    activeControllerPort = parsed.port
                    activeMixedPort = parsed.mixed
                    hasExternalUI = parsed.hasUI
                    if newlyAttached {
                        do {
                            let service = try await systemProxy.reconcile(port: parsed.mixed)
                            guard revision == ticket else { return }
                            activeSystemProxyService = service
                            proxyRequested = service != nil
                        } catch {
                            guard revision == ticket else { return }
                            self.error = error.localizedDescription
                        }
                    }
                    attach(Controller(port: parsed.port, secret: parsed.secret), secret: parsed.secret)
                    return
                }
            } catch {
                guard revision == ticket else { return }
                if runningWithTUN {
                    statusUnknown = true
                    networkStatus = "助手连接中断，正在确认隧道状态"
                    return
                }
                if tunEnabled || statusUnknown {
                    self.error = error.localizedDescription
                    statusUnknown = true
                    phase = status.exists ? .ready : .missing
                    return
                }
            }
        } else if runningWithTUN && currentHelper != .ready {
            statusUnknown = true
            networkStatus = "无法确认隧道状态，请检查后台助手"
            return
        }

        // Check local non-TUN core
        if await localCore.hasSession {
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
        let wasRunningTUN = runningWithTUN && phase == .running
        statusUnknown = false
        detach()
        runningWithTUN = false
        dashboardNeedsRestart = false
        do { try await systemProxy.disable() } catch {
            if revision == ticket { self.error = error.localizedDescription }
        }
        guard revision == ticket else { return }
        activeSystemProxyService = nil
        phase = status.exists ? .ready : .missing

        if wasRunningTUN, currentHelper == .ready,
            let diag = try? await send(.diagnostics),
            !diag.isEmpty, diag != "TUN 已停止", diag != "未启动"
        {
            if revision == ticket { error = diag }
        }
    }

    func primary() {
        switch phase {
        case .running: stop()
        case .ready: start()
        case .missing: selectFile()
        default: break
        }
    }

    func start() { start(tun: tunChecked) }

    private func start(tun: Bool) {
        guard !busy, !statusUnknown, phase == .ready || phase == .running else { return }
        if tun && helperStatusProvider() != .ready {
            promptAndInstallHelper(andEnableTUN: true, startAfterInstall: true)
            return
        }
        revision += 1
        let wasRunning = phase == .running
        let wasTUN = runningWithTUN
        let targetTUN = tun
        let targetProxy = proxyChecked
        phase = .starting
        error = nil
        message = nil

        Task {
            let uiPath = WebUIManager.activeRelativePath(in: directory)
            let options = TunnelProfile.RuntimeOptions(
                tunEnabled: targetTUN,
                mixedPort: TunnelProfile.defaultMixedPort,
                secret: UUID().uuidString,
                externalUIPath: uiPath)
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
                    guard await shutdown(tun: wasTUN) else { return }
                    phase = .starting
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
                hasExternalUI = plan.hasExternalUI
                dashboardNeedsRestart = false

                tunEnabled = targetTUN
                proxyRequested = targetProxy
                if targetProxy {
                    do {
                        activeSystemProxyService = try await systemProxy.enable(port: mixedPort)
                    } catch {
                        proxyRequested = false
                        fail("内核已启动，但设置系统代理失败，\(error.localizedDescription)")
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
                if targetTUN {
                    statusUnknown = true
                    await refresh()
                }
            }
        }
    }

    func stop() {
        guard phase == .running, !busy else { return }
        revision += 1
        phase = .stopping
        Task { await shutdown(tun: runningWithTUN) }
    }

    @discardableResult private func shutdown(tun: Bool) async -> Bool {
        networkTask?.cancel()
        networkTask = nil
        proxyRequested = false
        var errors: [String] = []
        do {
            try await systemProxy.disable()
            activeSystemProxyService = nil
        } catch { errors.append(error.localizedDescription) }
        if tun {
            do { _ = try await send(.stop) } catch {
                errors.append(error.localizedDescription)
                if (try? await send(.status)) != "" {
                    statusUnknown = true
                    phase = runningWithTUN ? .running : (hasConfig ? .ready : .missing)
                    if let controller { watchNetwork(controller) }
                    fail(errors.joined(separator: " · "))
                    return false
                }
            }
        }
        await localCore.stop()
        detach()
        runningWithTUN = false
        statusUnknown = false
        dashboardNeedsRestart = false
        message = nil
        error = nil
        phase = hasConfig ? .ready : .missing
        if !errors.isEmpty {
            fail(errors.joined(separator: " · "))
            return false
        }
        return true
    }

    func cleanupBeforeTerminate() async -> Bool {
        revision += 1
        phase = .stopping
        return await shutdown(tun: runningWithTUN || statusUnknown)
    }

    func repairNetwork() {
        guard !busy, phase != .running else { return }
        adjustingNetwork = true
        revision += 1
        Task {
            defer { adjustingNetwork = false }
            var failures: [String] = []
            if helperStatusProvider() == .ready {
                do {
                    guard try await send(.status).isEmpty else { throw TunnelError("请先停止 TUN。") }
                    _ = try await send(.stop)
                    statusUnknown = false
                } catch { failures.append(error.localizedDescription) }
            } else if helperStatusProvider() == .outdated {
                failures.append("请更新 TUN 后台助手后再检查 DNS。")
            }
            if !statusUnknown {
                do { try await systemProxy.disable() } catch { failures.append(error.localizedDescription) }
            }
            if failures.isEmpty {
                activeSystemProxyService = nil
                error = nil
                message = "已检查并还原 SingScope 保留的网络设置"
            } else {
                fail(failures.joined(separator: " · "))
            }
        }
    }

    // MARK: - Dual Independent Toggles

    func setSystemProxy(_ on: Bool) {
        guard !busy || phase == .loading, !statusUnknown, on != proxyChecked else { return }
        guard phase == .running else {
            systemProxyEnabled = on
            return
        }
        revision += 1
        adjustingNetwork = true
        Task {
            defer { adjustingNetwork = false }
            do {
                if on {
                    activeSystemProxyService = try await systemProxy.enable(port: activeMixedPort)
                    message = "已开启系统代理"
                } else {
                    try await systemProxy.disable()
                    activeSystemProxyService = nil
                    message = "已关闭系统代理"
                }
                proxyRequested = on
                systemProxyEnabled = on
                error = nil
            } catch { fail(error.localizedDescription) }
        }
    }

    func setTUN(_ on: Bool) {
        guard !busy || phase == .loading, !statusUnknown, on != tunChecked else { return }
        helperStatus = helperStatusProvider()
        if on && helperStatus != .ready {
            promptAndInstallHelper(andEnableTUN: true)
            return
        }
        if phase == .running { start(tun: on) } else { tunEnabled = on }
    }

    // MARK: - In-App TUN Helper Management

    func promptAndInstallHelper(andEnableTUN: Bool = false, startAfterInstall: Bool = false) {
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
        installHelper(andEnableTUN: andEnableTUN, startAfterInstall: startAfterInstall)
    }

    func installHelper(andEnableTUN: Bool = false, startAfterInstall: Bool = false) {
        guard !busy else { return }
        helperBusy = true
        error = nil
        Task {
            defer { helperBusy = false }
            do {
                if runningWithTUN {
                    revision += 1
                    phase = .stopping
                    guard await shutdown(tun: true) else { return }
                }
                try await HelperInstaller.install()
                helperStatus = helperStatusProvider()
                guard helperStatus == .ready else { throw TunnelError("TUN 后台助手版本仍需更新。") }
                statusUnknown = false
                message = "TUN 后台助手已就绪"
                if andEnableTUN {
                    helperBusy = false
                    if phase == .running || startAfterInstall { start(tun: true) } else { tunEnabled = true }
                }
            } catch is CancellationError {
                return
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    func uninstallHelper() {
        guard !busy else { return }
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
                    revision += 1
                    phase = .stopping
                    guard await shutdown(tun: true) else { return }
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

    // MARK: - Local Web Dashboard Management

    func downloadDashboard(_ dashboard: WebDashboard) {
        guard downloadingDashboard == nil else { return }
        downloadingDashboard = dashboard
        error = nil
        message = nil
        let proxyPort: UInt16? = phase == .running ? activeMixedPort : nil
        Task {
            defer { downloadingDashboard = nil }
            do {
                try await webUI.download(dashboard, proxyPort: proxyPort)
                installedDashboards = await webUI.installedDashboards()
                activeDashboard = await webUI.selectedDashboard()
                if phase == .running && activeDashboard == dashboard {
                    dashboardNeedsRestart = true
                    message = "已下载 \(dashboard.title)，重启内核后可通过本地 /ui 打开"
                } else {
                    message = "已下载 \(dashboard.title)"
                }
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    func selectDashboard(_ dashboard: WebDashboard) {
        Task {
            do {
                try await webUI.select(dashboard)
                activeDashboard = dashboard
                if phase == .running {
                    dashboardNeedsRestart = true
                    message = "已切换默认本地面板为 \(dashboard.title)，重启内核后生效"
                } else {
                    message = "已设为默认本地面板：\(dashboard.title)"
                }
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    func removeDashboard(_ dashboard: WebDashboard) {
        Task {
            do {
                try await webUI.remove(dashboard)
                installedDashboards = await webUI.installedDashboards()
                activeDashboard = await webUI.selectedDashboard()
                if phase == .running {
                    dashboardNeedsRestart = true
                }
                message = "已删除本地面板 \(dashboard.title)"
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    func openLocalDashboard() {
        guard let active = activeDashboard, installedDashboards.contains(active) else {
            selectedTab = .settings
            showWebPanels = true
            message = "请先在「本地 Web 面板」中下载一个面板（Zashboard / Metacubexd / Yacd）"
            reveal?()
            return
        }
        guard phase == .running, !controllerSecret.isEmpty else {
            reveal?()
            message = "启动 SingScope 后即可打开本地 \(active.title)"
            return
        }
        if !hasExternalUI || dashboardNeedsRestart {
            message = "本地面板变更需要重启内核后生效，请在「更多」中选择「重启内核」"
            reveal?()
            return
        }
        guard let url = active.localURL(port: activeControllerPort, secret: controllerSecret) else {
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
                    tunEnabled: tunEnabled, mixedPort: TunnelProfile.defaultMixedPort,
                    secret: UUID().uuidString)
                let result = try await store.checked(options: opts)
                error = nil
                message =
                    result.plan.tunEnabled
                    ? "sing-box 检查通过（TUN + 本机代理 \(String(result.plan.mixedPort))）"
                    : "sing-box 检查通过（本机代理 \(String(result.plan.mixedPort))）"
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
                    tunEnabled: tunEnabled, mixedPort: TunnelProfile.defaultMixedPort,
                    secret: UUID().uuidString)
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
        if api == controller && phase == .running {
            if networkTask == nil { watchNetwork(api) }
            return
        }
        detach()
        controller = api
        controllerSecret = secret
        phase = .running
        startMonitoring()
        watchNetwork(api)
    }

    func detach() {
        networkTask?.cancel()
        networkTask = nil
        networkStatus = ""
        monitorTask?.cancel()
        monitorTask = nil
        controller = nil
        controllerSecret = ""
        rate = nil
        frame = nil
        history = RateHistory()
        meter = Meter()
    }

    private func parseSession(_ value: String) -> (
        port: UInt16, secret: String, mixed: UInt16, hasUI: Bool
    )? {
        let parts = value.split(separator: ":")
        guard parts.count >= 2, let port = UInt16(parts[0]) else { return nil }
        let mixed = parts.count > 2 ? UInt16(parts[2]) ?? activeMixedPort : activeMixedPort
        return (port, String(parts[1]), mixed, parts.count > 3 ? parts[3] == "1" : hasExternalUI)
    }

    private func fail(_ text: String) {
        error = text
        reveal?()
    }

    private func startMonitoring() {
        monitorTask?.cancel()
        guard let api = controller else { return }
        frame = nil
        // A fresh foreground snapshot establishes the baseline for per-flow speeds.
        monitorTask = Task {
            var firstAfterStream = visible && rate != nil
            var failures = 0
            while !Task.isCancelled {
                do {
                    if !visible {
                        try await api.traffic { [weak self] tick in
                            await self?.received(tick) ?? false
                        }
                        failures = 0
                        return
                    }
                    let snapshot = try await api.monitor(after: meter.cursor)
                    try Task.checkCancellation()
                    failures = 0
                    accept(snapshot, time: Date.now.timeIntervalSince1970, preserveStream: firstAfterStream)
                    firstAfterStream = false
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    guard !Task.isCancelled else { return }
                    failures += 1
                    frame = nil
                    rate = nil
                    if failures >= 2 {
                        await refresh()
                        if phase != .running { return }
                    }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }

    @discardableResult private func received(_ tick: Rate) -> Bool {
        guard !Task.isCancelled else { return false }
        history.append(tick, at: Int(Date.now.timeIntervalSince1970))
        rate = tick
        return true
    }

    private func accept(_ snapshot: Snapshot, time: Double, preserveStream: Bool = false) {
        let result = meter.sample(snapshot, at: time)
        if result.newSession {
            history = RateHistory()
            rate = nil
        }
        let stale = history.points.last.map { Int(time) - $0.id > 2 } ?? true
        if stale || (result.hasRate && !preserveStream) {
            history.append(result.rate, at: Int(time))
            rate = result.rate
        }
        frame = result
    }

    // MARK: - Preview Fixtures

    func preview(_ preset: PreviewPreset) {
        isPreview = true
        installedDashboards = [.zashboard]
        activeDashboard = .zashboard
        hasExternalUI = true
        switch preset {
        case .running:
            selectedTab = .traffic
            hasConfig = true
            canRestore = true
            helperStatus = .ready
            tunEnabled = true
            runningWithTUN = true
            systemProxyEnabled = true
            activeSystemProxyService = "Wi-Fi"
            activeMixedPort = 7890
            phase = .running
            networkStatus = "网卡、路由和控制器正常 · DNS 接管"
            controllerSecret = "preview"
            for tick in 100...160 { accept(Demo.snapshot(tick, withHistory: true), time: Double(tick)) }
        case .idle:
            selectedTab = .traffic
            hasConfig = true
            canRestore = true
            helperStatus = .ready
            tunEnabled = false
            runningWithTUN = false
            systemProxyEnabled = true
            activeMixedPort = 7890
            phase = .ready
        case .settings:
            selectedTab = .settings
            hasConfig = true
            canRestore = true
            helperStatus = .ready
            tunEnabled = false
            runningWithTUN = false
            systemProxyEnabled = true
            activeMixedPort = 7890
            phase = .ready
        case .empty:
            selectedTab = .traffic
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

extension Model {
    /// The daemon owns TUN health. The UI owns per-service proxy state and the non-TUN core.
    private func watchNetwork(_ api: Controller) {
        networkTask?.cancel()
        let watch = makeNetworkWatch()
        networkTask = Task { [weak self] in
            var network = watch
            var failures = 0
            var nextReport = 0.0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self, self.controller == api else { return }
                guard self.phase == .running, !self.adjustingNetwork else { continue }
                let ticket = self.revision
                guard network.observe() == .probe else {
                    self.networkStatus = network.policy.summary
                    continue
                }
                if self.proxyRequested && network.checkSettings && !self.statusUnknown {
                    do {
                        let service = try await self.systemProxy.reconcile(port: self.activeMixedPort)
                        guard !Task.isCancelled, ticket == self.revision else { continue }
                        self.activeSystemProxyService = service
                        failures = 0
                        if service == nil {
                            self.proxyRequested = false
                            self.error = "系统代理设置已变化，SingScope 已让出控制。"
                        }
                    } catch {
                        guard !Task.isCancelled, ticket == self.revision else { continue }
                        network.recheck()
                        failures += 1
                        self.networkStatus = "正在复查系统代理"
                        if failures >= 3 {
                            self.proxyRequested = false
                            self.activeSystemProxyService = nil
                            self.error = error.localizedDescription
                            do { try await self.systemProxy.disable() } catch {
                                self.error = error.localizedDescription
                            }
                        }
                        continue
                    }
                }

                if self.runningWithTUN {
                    if self.statusUnknown || network.checkSettings || network.link.time >= nextReport {
                        nextReport = network.link.time + 12
                        if self.statusUnknown { await self.refresh() }
                        guard !Task.isCancelled, ticket == self.revision else { continue }
                        if let report = try? await self.send(.diagnostics), !Task.isCancelled,
                            ticket == self.revision
                        {
                            self.networkStatus = report
                        }
                    }
                    // Only the daemon resets TUN connections.
                    network.policy.acknowledgePath()
                    continue
                }

                let health: Recovery.Health
                if !(await self.localCore.isRunning) {
                    health = .exited
                } else if !(await api.alive()) {
                    health = .controller
                } else if network.policy.stale {
                    health = await api.roamingHealth()
                } else {
                    health = .local
                }
                guard network.stillCurrent(), ticket == self.revision, self.phase == .running else {
                    continue
                }
                let action = network.policy.assess(health, now: network.link.time)
                self.networkStatus = health == .local ? "本机控制器正常" : network.policy.summary
                switch action {
                case .stop:
                    self.revision += 1
                    self.phase = .stopping
                    if await self.shutdown(tun: false) { self.fail(network.policy.summary) }
                    return
                case .reset:
                    network.policy.resetResult(success: await api.resetConnections())
                    if !Task.isCancelled { self.networkStatus = network.policy.summary }
                case .restart:
                    self.networkStatus = network.policy.lastAction
                    do {
                        try await self.localCore.recover()
                        network.policy.restartResult(success: true)
                    } catch {
                        network.policy.restartResult(success: false)
                    }
                    guard !Task.isCancelled else { return }
                    self.networkStatus = network.policy.summary
                    network.recheck()
                default: break
                }
            }
        }
    }
}
