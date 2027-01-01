import SwiftUI

struct StatusBanner: View {
    @ObservedObject var model: Model

    var body: some View {
        if let text = model.error ?? model.message {
            let isError = model.error != nil
            HStack(spacing: 10) {
                Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                    .foregroundStyle(isError ? .orange : Color.accentColor)

                ViewThatFits(in: .vertical) {
                    Text(text)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ScrollView {
                        Text(text).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .font(.callout)
                .textSelection(.enabled)
                .frame(maxHeight: 72)
                .fixedSize(horizontal: false, vertical: true)

                if isError {
                    recoveryButton(text)
                    Button("复制") { copyToClipboard(text) }
                } else if model.dashboardNeedsRestart && model.phase == .running {
                    Button("重启生效", action: model.start)
                        .disabled(model.busy || model.statusUnknown)
                }

                Button("关闭提示", systemImage: "xmark.circle.fill") {
                    if isError { model.error = nil } else { model.message = nil }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("关闭提示")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(isError ? Color.orange.opacity(0.09) : Color.accentColor.opacity(0.06))
            .overlay(alignment: .bottom) { Divider() }
        }
    }

    @ViewBuilder private func recoveryButton(_ text: String) -> some View {
        if text.contains("TUN 后台助手") || text.contains("特权服务") || text.contains("helper") {
            Button(model.helperStatus == .outdated ? "更新助手…" : "安装助手…") {
                model.installHelper()
            }
            .disabled(model.busy)
        } else if text.contains("恢复失败") || text.contains("备份") {
            Button("修复网络设置", action: model.repairNetwork)
                .disabled(model.busy || model.phase == .running || model.statusUnknown)
        } else {
            Button("编辑配置", action: model.edit)
        }
    }
}

@MainActor
func copyToClipboard(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
}
