import AppKit
import Monitor
import SwiftUI
import TunnelKit
import UniformTypeIdentifiers

func bytes(_ value: Double) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"]
    var amount = value
    var i = 0
    while amount >= 1000 && i < units.count - 1 {
        amount /= 1000
        i += 1
    }
    return String(format: amount >= 100 || i == 0 ? "%.0f " : "%.2f ", amount) + units[i]
}

enum Phase: Equatable {
    case loading, missing, install, repair, ready, invalid, starting, running, recovering, stopping
    var active: Bool { self == .running || self == .recovering }
    var busy: Bool { self == .starting || self == .stopping || self == .loading }
    var label: String {
        switch self {
        case .loading: "正在读取状态"
        case .missing: "尚未配置"
        case .install: "未安装系统服务"
        case .repair: "系统服务不可用"
        case .ready: "已停止"
        case .invalid: "配置错误"
        case .starting: "正在启动 TUN"
        case .running: "TUN 运行中"
        case .recovering: "正在恢复网络"
        case .stopping: "正在停止 TUN"
        }
    }
    var action: String {
        switch self {
        case .missing: "导入配置…"
        case .install: "安装系统服务…"
        case .repair: "重新安装服务…"
        case .invalid: "检查配置"
        case .ready: "启动 TUN"
        case .running, .recovering: "停止 TUN"
        default: label + "…"
        }
    }
}

@MainActor final class Model: ObservableObject {
    @Published var phase = Phase.loading { didSet { changed?() } }
    @Published var frame: Frame?
    @Published var points: [Rate] = []
    @Published var summary: String?
    @Published var canRestore = false
    @Published var message: String?
    @Published var error: String? { didSet { changed?() } }
    @Published var recoveryReport = ""
    @Published var logs: String?
    @Published var searchRequest = 0
    var changed: (() -> Void)?
    var reveal: (() -> Void)?
    private let store: ConfigStore
    private let installed: () -> Bool
    private let send: (TunnelCommand) async throws -> String

    init(
        store: ConfigStore = .shared, installed: @escaping () -> Bool = { TunnelID.installed },
        send: @escaping (TunnelCommand) async throws -> String = { try await TunnelClient.send($0) }
    ) {
        self.store = store
        self.installed = installed
        self.send = send
    }
    private var controller: Controller?
    private var task: Task<Void, Never>?
    private var meter = Meter()
    private(set) var rate: Rate? { didSet { changed?() } }
    private var revision = 0
    private var syncing = false
    private var refreshAgain = false
    private var invalidProfile = false
    private var migrated = false
    var visible = false {
        didSet { if visible != oldValue { monitor() } }
    }
    var directory: URL { URL.applicationSupportDirectory.appending(path: "SingScope") }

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
        do {
            if !migrated {
                try await store.migrate()
                migrated = true
            }
            let status = await store.status()
            let installed = installed()
            guard revision == ticket else { return }
            if phase == .repair { error = nil }
            let key = installed ? try await send(.status) : ""
            guard revision == ticket else { return }
            summary = status.summary
            canRestore = status.canRestore
            if !key.isEmpty {
                attach(Controller(port: TunnelProfile.port, secret: key))
            } else {
                let wasActive = controller != nil
                detach()
                phase =
                    !status.exists
                    ? .missing
                    : status.summary == nil || invalidProfile ? .invalid : installed ? .ready : .install
                if wasActive {
                    let report = try? await send(.diagnostics)
                    guard revision == ticket else { return }
                    error = report ?? "TUN 已停止"
                }
            }
        } catch {
            guard revision == ticket else { return }
            self.error = error.localizedDescription
            phase = !migrated ? .invalid : controller == nil ? .repair : .recovering
        }
    }

    func primary() {
        switch phase {
        case .running, .recovering: stop()
        case .ready: start()
        case .install, .repair:
            let pkg = Bundle.main.bundleURL.deletingLastPathComponent().appending(path: "SingScope-Tunnel.pkg")
            if !NSWorkspace.shared.open(pkg) { fail("请把应用和配套的 SingScope-Tunnel.pkg 放在同一目录。") }
        case .invalid: if migrated { check() } else { Task { await refresh() } }
        case .missing: selectFile()
        default: break
        }
    }

    private func fail(_ text: String) {
        error = text
        reveal?()
    }

    func start() {
        guard phase == .ready || phase.active else { return }
        revision += 1
        let old = phase
        phase = .starting
        error = nil
        message = nil
        Task {
            let raw: Data
            do { raw = try await store.checked().raw } catch {
                invalidProfile = true
                phase = old.active ? old : .invalid
                fail(error.localizedDescription)
                return
            }
            do {
                invalidProfile = false
                if old.active {
                    _ = try await send(.stop)
                    detach()
                }
                let key = try await send(.start(raw))
                guard !key.isEmpty else { throw TunnelError("服务未返回运行状态。") }
                attach(Controller(port: TunnelProfile.port, secret: key))
            } catch {
                phase = controller == nil ? .ready : old
                await refresh()
                fail(error.localizedDescription)
            }
        }
    }

    func stop(quit: Bool = false) {
        guard phase.active else { return }
        revision += 1
        phase = .stopping
        Task {
            do {
                _ = try await send(.stop)
                detach()
                error = nil
                message = nil
                phase = .ready
                if quit { NSApp.terminate(nil) } else { await refresh() }
            } catch {
                phase = .recovering
                await refresh()
                fail(error.localizedDescription)
            }
        }
    }

    func connection(_ id: String? = nil) {
        guard let controller, phase.active else { return }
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
        guard installed() else { return }
        reveal?()
        Task {
            do {
                let text = try await send(.recentLog)
                logs = text.isEmpty ? "暂无内核输出" : text
            } catch { fail(error.localizedDescription) }
        }
    }

    func edit() {
        Task {
            do {
                guard migrated else { throw TunnelError("请先解决配置迁移冲突。") }
                let file = try await store.editableFile()
                if !NSWorkspace.shared.open(file) { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                await refresh()
            } catch { fail(error.localizedDescription) }
        }
    }

    func check() {
        guard migrated else {
            Task { await refresh() }
            return
        }
        reveal?()
        Task {
            do {
                let plan = try await store.checked().plan
                error = nil
                invalidProfile = false
                message = "检查通过"
                summary = plan.summary
                await refresh()
            } catch {
                invalidProfile = true
                if !phase.active && !phase.busy { phase = .invalid }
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
                guard migrated else { throw TunnelError("请先解决配置迁移冲突。") }
                let candidate = try await store.preview(source: source)
                let alert = NSAlert()
                alert.messageText = candidate.restoring ? "恢复上一版配置？" : "导入配置？"
                alert.informativeText = candidate.summary + (candidate.replacing ? "\n当前配置将自动备份。" : "")
                alert.addButton(withTitle: candidate.restoring ? "恢复" : "导入")
                alert.addButton(withTitle: "取消")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                try await store.save(candidate)
                invalidProfile = false
                error = nil
                message = phase.active ? "配置已保存，重启 TUN 后生效" : "配置已保存"
                await refresh()
            } catch { fail(error.localizedDescription) }
        }
    }

    func attach(_ api: Controller) {
        guard api != controller else { return }
        detach()
        controller = api
        phase = .running
        monitor()
    }

    func detach() {
        task?.cancel()
        task = nil
        controller = nil
        rate = nil
        recoveryReport = ""
        frame = nil
        points = []
        meter = Meter()
    }

    private func monitor() {
        task?.cancel()
        guard let api = controller else { return }
        meter = Meter()
        frame = nil
        points = []
        task = Task {
            var nextReport = ContinuousClock.now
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
                    if ContinuousClock.now >= nextReport {
                        nextReport = .now + .seconds(8)
                        if let report = try? await send(.diagnostics), !Task.isCancelled,
                            report != recoveryReport
                        {
                            recoveryReport = report
                        }
                    }
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    guard !Task.isCancelled else { return }
                    frame = nil
                    rate = nil
                    meter = Meter()
                    if phase.active {
                        phase = .recovering
                        await refresh()
                    }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }

    @discardableResult private func received(_ tick: Rate) -> Bool {
        guard !Task.isCancelled else { return false }
        rate = tick
        if phase == .recovering { phase = .running }
        return true
    }

    private func accept(_ snapshot: Snapshot, time: Double) {
        let result = meter.sample(snapshot, at: time)
        frame = result
        received(result.rate)
        points.append(result.rate)
        if points.count > 60 { points.removeFirst() }
    }

    func preview(_ state: Phase) {
        phase = state
        if state != .missing { summary = "默认出站 VLESS · 2 个出站 · 9 条路由规则 · 3 个 DNS" }
        if state.active {
            for tick in 100...160 { accept(Demo.snapshot(tick), time: Double(tick)) }
        }
    }
}
