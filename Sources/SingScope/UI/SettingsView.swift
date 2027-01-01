import SwiftUI
import TunnelKit

struct SettingsView: View {
    @ObservedObject var model: Model

    var body: some View {
        Form {
            Section("通用") {
                LoginItemToggle()
                Toggle("打开时自动连接", isOn: $model.autoConnect)
                Toggle("打开时隐藏主窗口", isOn: $model.hideOnLaunch)
                Picker("菜单栏显示", selection: $model.barStyle) {
                    ForEach(MenuBarStyle.allCases, id: \.self) { Text($0.rawValue) }
                }
            }

            Section("网络与诊断") {
                LabeledContent {
                    helperActions
                        .disabled(model.busy)
                } label: {
                    Text("TUN 后台助手")
                    Text(model.helperStatus.label)
                        .foregroundStyle(model.helperStatus == .outdated ? Color.orange : Color.secondary)
                }

                LabeledContent {
                    Button("修复网络设置") { model.repairNetwork() }
                        .fixedSize()
                        .disabled(model.busy || model.phase == .running || model.statusUnknown)
                        .help("停止后检查并恢复 SingScope 接管的系统代理与 DNS")
                } label: {
                    Text("网络状态")
                    Text(model.networkStatus.isEmpty ? model.phase.label : model.networkStatus)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .controlSize(.regular)
    }

    @ViewBuilder private var helperActions: some View {
        if model.helperBusy {
            ProgressView().controlSize(.small)
                .accessibilityLabel("正在管理 TUN 后台助手")
        } else if model.helperStatus == .notInstalled {
            Button("安装助手…") { model.installHelper() }
        } else {
            Menu(model.helperStatus == .outdated ? "更新或卸载" : "管理助手") {
                Button(model.helperStatus == .outdated ? "更新…" : "重新安装…") { model.installHelper() }
                Divider()
                Button("卸载…", systemImage: "trash", role: .destructive) { model.uninstallHelper() }
            }
            .fixedSize()
        }
    }
}
