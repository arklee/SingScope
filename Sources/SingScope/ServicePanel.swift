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
                    message = "本机内核已停止。"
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

    func attach(_ profile: LocalProfile) {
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

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("配置与启动", systemImage: "cpu").font(.title2.bold())
                Spacer()
                if model.working { ProgressView().controlSize(.small) }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Picker("模式", selection: $model.showTunnel) {
                Text("主配置 · 本机试用与 TUN").tag(true)
                Text("高级 · 独立内核").tag(false)
            }.labelsHidden().pickerStyle(.segmented).disabled(model.tunnel || model.working)
                .onChange(of: model.showTunnel) { model.message = nil }
            if model.showTunnel || model.tunnel {
                TunnelPanel(model: model).disabled(model.working)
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
                        if model.trial {
                            Text(
                                "正在试用 tun.json 的出站和规则。请在单个应用中设置 HTTP 或 SOCKS5 代理 127.0.0.1:17890。停止后可改用 config.json。"
                            )
                        } else {
                            Text("此处使用 config.json，初始配置仅直连。要试用 tun.json 的节点，请前往「主配置」选择「本机试用」。")
                        }
                        Text("退出 SingScope 后内核继续运行，注销时结束。重新打开会自动接管。")
                            .foregroundStyle(.secondary)
                        HStack {
                            if model.trial {
                                Button("显示配置") { model.operate(.reveal) }
                            } else {
                                Button("显示配置") { model.perform(.edit) }
                                Button("检查配置") { model.perform(.check) }
                            }
                            Button("日志") { model.perform(.log) }
                            Spacer()
                            if model.managed != nil || model.needsCleanup {
                                Button(model.trial ? "停止试用" : "停止") { model.perform(.stop) }
                            }
                            if !model.trial {
                                Button(model.managed == nil ? "启动内核" : "应用并重启") { model.perform(.apply) }
                                    .buttonStyle(.borderedProminent)
                            }
                        }
                    }.padding(8)
                }.disabled(model.working)
            }
            if let message = model.message {
                Text(message).font(.callout).textSelection(.enabled).lineLimit(6)
            }
            if !model.showTunnel && !model.tunnel && model.managed == nil && !model.needsCleanup {
                DisclosureGroup("只读连接其他本机内核", isExpanded: $external) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("仅连接 127.0.0.1 的 Clash API，密钥仅本次使用。")
                        TextField("控制器端口", text: $port)
                        SecureField("API 密钥", text: $token)
                        HStack {
                            Button("离线演示") {
                                model.start(simulate: true)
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
                }.disabled(model.working)
            }
        }.padding(22).frame(width: 540)
    }
}
