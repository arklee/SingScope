import AppKit
import CoreService
import Monitor
import SwiftUI
import TunnelKit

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

    func validate() throws -> Data {
        let raw = try Data(contentsOf: reveal())
        let generated = try TunnelProfile.render(raw, secret: UUID().uuidString)
        try CoreCheck.validate(
            generated, binary: Bundle.main.bundleURL.appending(path: "Contents/Helpers/sing-box"))
        return raw
    }
}

extension Model {
    enum TunnelOperation { case refresh, reveal, check, connect, disconnect }

    func syncTunnel() async throws {
        installed = TunnelID.installed
        let key = installed ? try await TunnelClient.send(.status) : ""
        recoveryReport = installed ? (try? await TunnelClient.send(.diagnostics)) ?? "" : ""
        if !key.isEmpty {
            guard !tunnel else { return }
            tunnel = true
            start(Controller(port: TunnelProfile.port, secret: key))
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
                    _ = try await TunnelFiles.shared.validate()
                    blockers = try await Task.detached { try TunnelGuard.inspect() }.value
                    message = "配置检查通过，未启动隧道。"
                case .connect:
                    guard managed == nil, !needsCleanup, !tunnel, TunnelID.installed,
                        try await CoreService.shared.current() == nil
                    else {
                        throw TunnelError("请先停止本机代理并检查服务状态。")
                    }
                    let raw = try await TunnelFiles.shared.validate()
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
                if operation == .connect || operation == .disconnect { try? await syncTunnel() }
                blockers = (try? await Task.detached { try TunnelGuard.inspect() }.value) ?? ["无法检查网络状态"]
                message = error.localizedDescription
            }
        }
    }
}

struct TunnelPanel: View {
    @ObservedObject var model: Model
    @State private var confirm = false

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
                if model.managed != nil || model.needsCleanup {
                    Text("请先停止本机代理。").foregroundStyle(.orange)
                }
                if !model.tunnel && !model.blockers.isEmpty {
                    Label(model.blockers.joined(separator: " · "), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                Text("启动后通过 utun 接管 IPv4 和 IPv6 默认流量。保留系统 DNS 设置。初始 tun.json 仅直连，请先配置自己的出站和规则。")
                    .fixedSize(horizontal: false, vertical: true)
                Divider()
                Label("唤醒与切网自动恢复", systemImage: "arrow.triangle.2.circlepath").font(.headline)
                if model.installed && !model.recoveryReport.isEmpty && model.recoveryReport != "未启动" {
                    Text(model.recoveryReport).font(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("退出界面后仍会检查网络。默认只检查本机，网络恢复后可能断开旧连接。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("显示配置") { model.operate(.reveal) }
                    Button("检查配置") { model.operate(.check) }
                    Spacer()
                    if model.tunnel {
                        Button("停止 TUN") { model.operate(.disconnect) }
                    } else {
                        Menu("安装包") {
                            Button("显示安装或升级包") { showPackage("SingScope-Tunnel") }
                            Button("显示卸载包") { showPackage("Remove-SingScope-Tunnel") }
                        }.fixedSize()
                        Button("启动 TUN") { confirm = true }
                            .buttonStyle(.borderedProminent)
                            .disabled(
                                !model.installed || !model.blockers.isEmpty || model.managed != nil
                                    || model.needsCleanup)
                    }
                }
            }.padding(8)
        }.onAppear { model.operate(.refresh) }
            .task(id: model.tunnel) {
                guard model.tunnel else { return }
                while !Task.isCancelled {
                    if let report = try? await TunnelClient.send(.diagnostics), !Task.isCancelled {
                        model.recoveryReport = report
                    }
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                }
            }
            .alert("启动 TUN 并接管默认路由？", isPresented: $confirm) {
                Button("取消", role: .cancel) {}
                Button("启动 TUN") { model.operate(.connect) }
            } message: {
                Text("已有网络连接可能中断。请确认已退出其他代理，并检查 tun.json 中的出站。")
            }
    }
}
