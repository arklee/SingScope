import AppKit
import CoreService
import SwiftUI

extension Model {
    enum Operation { case restore, edit, check, apply, stop, log }

    func perform(_ operation: Operation) {
        guard !working, !tunnel else { return }
        working = true
        message = nil
        let service = CoreService.shared
        Task {
            defer {
                working = false
                changed?()
            }
            do {
                switch operation {
                case .restore:
                    if let profile = try await service.current() {
                        attach(profile)
                    } else {
                        start()
                        try await syncTunnel()
                    }
                case .edit:
                    let file = try await service.editableFile()
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                case .check:
                    let validated = try await service.check()
                    message = "配置检查通过 · 本机端口 " + portsText(validated)
                case .apply:
                    attach(try await service.apply())
                    message = "内核已就绪"
                case .stop:
                    try await service.stop()
                    managed = nil
                    needsCleanup = false
                    start()
                    message = "内核已停止，已切回离线演示"
                case .log:
                    let log = await service.logFile()
                    if !NSWorkspace.shared.open(log) { message = "暂无内核日志" }
                }
            } catch {
                message = error.localizedDescription
                if operation == .apply || operation == .stop || operation == .restore {
                    do {
                        if let p = try await service.current() {
                            attach(p)
                        } else if managed != nil || operation == .restore {
                            managed = nil
                            start()
                        }
                    } catch {
                        needsCleanup = true
                        message = error.localizedDescription
                    }
                }
            }
        }
    }

    private func attach(_ profile: LocalProfile) {
        needsCleanup = false
        managed = profile
        start(profile.controller)
    }

    func portsText(_ profile: LocalProfile) -> String {
        profile.ports.map { String($0) }.joined(separator: "、")
    }
}

struct ServicePanel: View {
    @ObservedObject var model: Model
    @Environment(\.dismiss) var dismiss
    @State private var token = ""
    @State private var port = "9090"
    @State private var external = false
    @State private var showTunnel = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("内核管理", systemImage: "cpu").font(.title2.bold())
                Spacer()
                if model.working { ProgressView().controlSize(.small) }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Picker("模式", selection: $showTunnel) {
                Text("本机代理").tag(false)
                Text("原生 TUN").tag(true)
            }.labelsHidden().pickerStyle(.segmented).disabled(model.tunnel)
                .onChange(of: showTunnel) { model.message = nil }
            if showTunnel || model.tunnel {
                TunnelPanel(model: model)
            } else {
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("本机代理").font(.headline)
                            Spacer()
                            if let p = model.managed {
                                Text(model.failed ? "控制器暂不可用" : "127.0.0.1 · " + model.portsText(p))
                                    .foregroundStyle(model.failed ? Color.orange : Color.teal)
                            } else {
                                Text(model.needsCleanup ? "服务异常" : "未启动").foregroundStyle(.secondary)
                            }
                        }
                        Text("初始配置仅在本机 17890 端口提供 HTTP 和 SOCKS 直连。可编辑 config.json 添加自己的节点。不会更改系统代理或启用 TUN。")
                        Text("退出 SingScope 后内核继续运行，注销时结束。重新打开会自动接管。")
                            .foregroundStyle(.secondary)
                        HStack {
                            Button("显示配置") { model.perform(.edit) }
                            Button("检查配置") { model.perform(.check) }
                            Button("日志") { model.perform(.log) }
                            Spacer()
                            if model.managed != nil || model.needsCleanup {
                                Button("停止") { model.perform(.stop) }
                            }
                            Button(model.managed == nil ? "启动内核" : "应用并重启") { model.perform(.apply) }
                                .buttonStyle(.borderedProminent)
                        }
                    }.padding(8)
                }
            }
            if let message = model.message {
                Text(message).font(.callout).textSelection(.enabled).lineLimit(6)
            }
            if !showTunnel && !model.tunnel && model.managed == nil && !model.needsCleanup {
                DisclosureGroup("只读连接其他本机内核", isExpanded: $external) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("仅连接 127.0.0.1 的 Clash API，密钥仅本次使用。")
                        TextField("控制器端口", text: $port)
                        SecureField("API 密钥", text: $token)
                        HStack {
                            Button("离线演示") {
                                model.start()
                                dismiss()
                            }
                            Spacer()
                            Button("连接") {
                                if let p = UInt16(port), p > 0 {
                                    model.start(.init(port: p, secret: token))
                                    dismiss()
                                }
                            }.disabled((UInt16(port) ?? 0) == 0)
                        }
                    }.padding(.top, 8)
                }
            }
        }.onAppear { showTunnel = model.tunnel }.padding(22).frame(width: 510).disabled(model.working)
    }
}
