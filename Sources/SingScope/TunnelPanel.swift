import AppKit
import CoreService
import Monitor
import SwiftUI
import TunnelKit

private struct Preview: Identifiable, Sendable {
    let id = UUID()
    let trial: Bool
    let data: Data
    let summary: String
}

private actor TunnelFiles {
    static let shared = TunnelFiles()
    private let file = URL.applicationSupportDirectory.appending(path: "SingScope/tun.json")

    func reveal() throws -> URL {
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        if !FileManager.default.fileExists(atPath: file.path) {
            try TunnelProfile.example.write(to: file, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        return file
    }

    func validate(trial: Bool = false) throws -> Preview {
        let raw = try Data(contentsOf: reveal())
        let plan = try TunnelProfile.prepare(raw, secret: UUID().uuidString)
        let runtime = try trial ? plan.localTrial() : plan.config
        try CoreCheck.validate(
            runtime, binary: Bundle.main.bundleURL.appending(path: "Contents/Helpers/sing-box"))
        let details = trial ? "" : plan.probe == nil ? " · 仅本地检查" : " · 已配置 HTTPS 探测，失败时会直连探测站点"
        return Preview(trial: trial, data: trial ? runtime : raw, summary: plan.summary + details)
    }
}

extension Model {
    enum TunnelOperation {
        case refresh, reveal, check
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
                    let url = try await TunnelFiles.shared.reveal()
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                case .check:
                    let checked = try await TunnelFiles.shared.validate()
                    blockers = try await Task.detached { try TunnelGuard.inspect() }.value
                    message = "配置检查通过 · " + checked.summary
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

    private func confirm(trial: Bool) {
        guard !model.working else { return }
        model.working = true
        model.message = nil
        Task {
            defer { model.working = false }
            do { preview = try await TunnelFiles.shared.validate(trial: trial) } catch {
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
                    Label("原生 TUN", systemImage: "network").font(.headline)
                    Spacer()
                    Text(model.tunnel ? "已启动" : model.installed ? "特权服务已安装" : "特权服务未安装")
                        .foregroundStyle(.secondary)
                    Button("刷新") { model.operate(.refresh) }
                }
                Text("tun.json").font(.headline)
                HStack {
                    Button("显示配置") { model.operate(.reveal) }
                    Button("检查配置") { model.operate(.check) }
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
                Label("全局接管", systemImage: "point.3.connected.trianglepath.dotted").font(.headline)
                if model.managed != nil || model.needsCleanup {
                    Text(model.trial ? "全局接管前请先停止试用。" : "请先停止本机代理。").foregroundStyle(.orange)
                }
                if !model.tunnel && !model.blockers.isEmpty {
                    Label(
                        model.blockers.joined(separator: " · "), systemImage: "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(.orange)
                }
                Text("TUN 接管 IPv4 和 IPv6 默认流量，沿用系统 DNS。退出界面后服务继续运行。")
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
            .alert(item: $preview) { item in
                let warning =
                    item.trial
                    ? "仅启动本机 HTTP / SOCKS5 代理。其他本机进程也可访问 127.0.0.1:17890。若有其他 VPN 运行，出站流量仍可能经过它。"
                    : "将接管默认路由。已有连接可能中断，DNS 仍由系统处理。重建期间流量可能直连。"
                return Alert(
                    title: Text(item.trial ? "启动本机试用？" : "启动 TUN 并接管默认路由？"),
                    message: Text(item.summary + "\n\n" + warning),
                    primaryButton: .default(Text(item.trial ? "启动试用" : "启动 TUN")) {
                        model.operate(item.trial ? .trial(item.data) : .connect(item.data))
                    }, secondaryButton: .cancel(Text("取消")))
            }
    }
}
