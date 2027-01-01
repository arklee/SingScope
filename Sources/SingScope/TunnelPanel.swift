import AppKit
import CoreService
import Monitor
import SwiftUI
import TunnelKit
import UniformTypeIdentifiers

private struct Preview: Identifiable {
    enum Action {
        case run(trial: Bool, data: Data)
        case save(ProfileStore.Candidate)
    }
    let id = UUID()
    let action: Action
    let summary: String
}

extension Model {
    enum TunnelOperation {
        case refresh, reveal, edit, check
        case save(ProfileStore.Candidate)
        case connect(Data)
        case trial(Data)
        case disconnect
    }

    func syncTunnel() async throws {
        installed = TunnelID.installed
        let key = installed ? try await TunnelClient.send(.status) : ""
        recoveryReport = installed ? (try? await TunnelClient.send(.diagnostics)) ?? "" : ""
        if !key.isEmpty {
            let controller = Controller(port: TunnelProfile.port, secret: key)
            guard !tunnel || controller != source else { return }
            tunnel = true
            showTunnel = true
            start(controller)
        } else if tunnel {
            tunnel = false
            start()
            message = "TUN 已停止。"
        }
    }

    func operate(_ operation: TunnelOperation) {
        guard !working else { return }
        message = nil
        working = true
        Task {
            defer {
                working = false
                changed?()
            }
            do {
                switch operation {
                case .refresh:
                    try await syncTunnel()
                    if !tunnel { blockers = try await Task.detached { try TunnelGuard.inspect() }.value }
                case .reveal:
                    let url = try await ProfileStore.shared.editableFile()
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                case .edit:
                    let url = try await ProfileStore.shared.editableFile()
                    if !NSWorkspace.shared.open(url) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                case .check:
                    _ = try await ProfileStore.shared.checked()
                    message = "本机试用与 TUN 配置检查通过。未测试服务器连通性。"
                case .save(let candidate):
                    try await ProfileStore.shared.save(candidate)
                    message = "已保存 tun.json。" + (trial || tunnel ? "当前连接未改变，下次启动生效。" : "未启动代理。")
                case .trial(let local):
                    guard !tunnel, managed == nil, !needsCleanup else { throw TunnelError("请先停止现有内核。") }
                    attach(try await CoreService.shared.apply(trial: local))
                    showTunnel = true
                case .connect(let raw):
                    guard managed == nil, !needsCleanup, !tunnel, TunnelID.installed,
                        try await CoreService.shared.current() == nil
                    else {
                        throw TunnelError("请先停止本机代理并检查服务状态。")
                    }
                    try await Task.detached { try TunnelGuard.check() }.value
                    let key = try await TunnelClient.send(.start(raw))
                    guard !key.isEmpty else { throw TunnelError("未收到控制器凭据。") }
                    tunnel = true
                    start(Controller(port: TunnelProfile.port, secret: key))
                    recoveryReport = "正在检查隧道"
                    message = "TUN 已启动。"
                case .disconnect:
                    _ = try await TunnelClient.send(.stop)
                    tunnel = false
                    start()
                    recoveryReport = ""
                    message = "TUN 已停止。"
                }
            } catch {
                switch operation {
                case .connect, .disconnect: try? await syncTunnel()
                default: break
                }
                blockers = (try? await Task.detached { try TunnelGuard.inspect() }.value) ?? ["无法检查网络状态"]
                message = error.localizedDescription
            }
        }
    }
}

struct TunnelPanel: View {
    @ObservedObject var model: Model
    @State private var preview: Preview?
    @State private var status: ProfileStore.Status?
    var previewSummary: String?

    private func importProfile(restore: Bool) {
        guard !model.working else { return }
        model.message = nil
        model.working = true
        Task {
            defer { model.working = false }
            var source: URL?
            if !restore {
                let picker = NSOpenPanel()
                picker.allowedContentTypes = [.json]
                picker.prompt = "预览导入"
                picker.message = "请选择本地 sing-box JSON。原文件不会被修改。"
                guard await picker.begin() == .OK, let file = picker.url else { return }
                source = file
            }
            do {
                let candidate = try await ProfileStore.shared.preview(source: source)
                preview = Preview(action: .save(candidate), summary: candidate.summary)
            } catch {
                model.message = error.localizedDescription
            }
        }
    }

    private func confirm(trial: Bool) {
        guard !model.working else { return }
        model.working = true
        model.message = nil
        Task {
            defer { model.working = false }
            do {
                let (raw, plan) = try await ProfileStore.shared.checked()
                var summary = plan.summary
                if !trial {
                    summary += plan.probe == nil ? " · 仅本地检查" : " · HTTPS 探测失败时会直连探测站点"
                }
                if plan.insecureTLS { summary += "\n有出站关闭了 TLS 证书校验。" }
                preview = Preview(
                    action: .run(trial: trial, data: try trial ? plan.localTrial() : raw), summary: summary)
            } catch {
                model.message = error.localizedDescription
            }
        }
    }

    private func showPackage(_ name: String) {
        let url = Bundle.main.bundleURL.deletingLastPathComponent().appending(path: name + ".pkg")
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            model.message = "请在构建目录 dist 中找到与当前应用配套的安装包。"
        }
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("tun.json", systemImage: "doc.text").font(.headline)
                    Spacer()
                    Button("导入配置…") { importProfile(restore: false) }
                    Button("编辑") { model.operate(.edit) }
                    Button("检查") { model.operate(.check) }
                    Menu {
                        Button("在 Finder 中显示") { model.operate(.reveal) }
                        Button("恢复上一版…") { importProfile(restore: true) }.disabled(status?.canRestore != true)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }.menuStyle(.borderlessButton).fixedSize().help("显示文件或恢复上一版")
                }
                Text(status?.summary ?? previewSummary ?? "读取配置中…").font(.callout).foregroundStyle(.secondary)
                Text("编辑出站、路由和 DNS。入站和控制接口由应用生成。修改后下次启动生效。")
                    .foregroundStyle(.secondary)
                Divider()
                HStack {
                    Label("本机试用", systemImage: "desktopcomputer").font(.headline)
                    Spacer()
                    if model.trial {
                        Button("停止试用") { model.perform(.stop) }
                    } else if !model.tunnel {
                        Button("本机试用…") { confirm(trial: true) }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.managed != nil || model.needsCleanup)
                    }
                }
                if model.trial {
                    Text("本机试用中 · 在单个应用中设置 HTTP 或 SOCKS5 代理 127.0.0.1:17890。修改配置后请停止试用再启动。").textSelection(
                        .enabled)
                } else if !model.tunnel {
                    Text("本机试用只监听 127.0.0.1:17890，复用此配置的出站和规则。无需特权服务，不更改系统代理、DNS 或路由。")
                        .foregroundStyle(.secondary)
                }
                Divider()
                HStack {
                    Label("原生 TUN", systemImage: "network").font(.headline)
                    Spacer()
                    Text(model.tunnel ? "已启动" : model.installed ? "特权服务已安装" : "特权服务未安装")
                        .foregroundStyle(.secondary)
                    Button("刷新") { model.operate(.refresh) }
                }
                if model.managed != nil || model.needsCleanup {
                    Text(model.trial ? "全局接管前请先停止试用。" : "请先停止本机代理。").foregroundStyle(.orange)
                }
                if !model.tunnel && !model.blockers.isEmpty {
                    Label(
                        model.blockers.joined(separator: " · "), systemImage: "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(.orange)
                }
                Text("接管 IPv4 和 IPv6 默认流量，不修改系统 DNS 设置。退出界面后服务继续运行。")
                HStack {
                    if model.tunnel {
                        Button("停止 TUN") { model.operate(.disconnect) }
                    } else {
                        Menu("安装包") {
                            Button("显示安装或升级包") { showPackage("SingScope-Tunnel") }
                            Button("显示卸载包") { showPackage("Remove-SingScope-Tunnel") }
                        }.fixedSize()
                        Spacer()
                        Button("启动 TUN…") { confirm(trial: false) }
                            .disabled(
                                !model.installed || !model.blockers.isEmpty || model.managed != nil
                                    || model.needsCleanup)
                    }
                }
                Divider()
                Label("唤醒与切网自动恢复", systemImage: "arrow.triangle.2.circlepath").font(.headline)
                if model.installed && !model.recoveryReport.isEmpty && model.recoveryReport != "未启动" {
                    Text(model.recoveryReport).font(.callout).textSelection(.enabled)
                }
                Text("默认仅检查本机，必要时重置旧连接。可在 tun.json 添加 recovery_url，使用自有 HTTPS 地址检查默认出站。")
                    .foregroundStyle(.secondary)
            }.fixedSize(horizontal: false, vertical: true).padding(8)
        }.onAppear { model.operate(.refresh) }
            .task(id: model.working) {
                if !model.working { status = await ProfileStore.shared.status() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) {
                _ in
                Task { status = await ProfileStore.shared.status() }
            }
            .alert(item: $preview) { item in
                switch item.action {
                case .save(let candidate):
                    let detail = candidate.replacing ? "替换 tun.json 并保留上一版。" : "另存为本机 tun.json。"
                    return Alert(
                        title: Text(candidate.restoring ? "恢复上一版配置？" : "导入配置？"),
                        message: Text(item.summary + "\n\n" + detail + "不会启动或重启内核。"),
                        primaryButton: .default(Text(candidate.restoring ? "恢复" : "保存配置")) {
                            model.operate(.save(candidate))
                        }, secondaryButton: .cancel(Text("取消")))
                case .run(let trial, let data):
                    let warning =
                        trial
                        ? "仅启动本机 HTTP / SOCKS5 代理。其他本机进程也可访问 127.0.0.1:17890。若有其他 VPN 运行，出站流量仍可能经过它。"
                        : "将接管默认路由。已有连接可能中断，不修改系统 DNS 设置。重建期间流量可能直连。"
                    return Alert(
                        title: Text(trial ? "启动本机试用？" : "启动 TUN 并接管默认路由？"),
                        message: Text(item.summary + "\n\n" + warning),
                        primaryButton: .default(Text(trial ? "启动试用" : "启动 TUN")) {
                            model.operate(trial ? .trial(data) : .connect(data))
                        }, secondaryButton: .cancel(Text("取消")))
                }
            }
    }
}
