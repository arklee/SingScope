import Monitor
import SwiftUI

struct ConfigView: View {
    @ObservedObject var model: Model

    var body: some View {
        Form {
            Section("配置文件") {
                if model.hasConfig {
                    currentFile
                } else {
                    LabeledContent("尚未配置") {
                        Button("新建直连模板", action: model.edit)
                    }
                }

                LabeledContent("导入与备份") {
                    HStack(spacing: 8) {
                        if model.canRestore {
                            Button("恢复上一版…") { model.replace(with: nil) }
                        }
                        Button("导入配置…", action: model.selectFile)
                    }
                }
            }

            Section {
                ForEach(WebDashboard.allCases) { dashboard in
                    DashboardRow(model: model, dashboard: dashboard)
                }
            } header: {
                Text("本地 Web 面板")
            } footer: {
                Text("面板由本机 sing-box 托管，仅可通过 127.0.0.1 访问。")
            }
        }
        .formStyle(.grouped)
        .controlSize(.regular)
    }

    private var currentFile: some View {
        let file = model.directory.appending(path: "config.json")
        let path = file.path(percentEncoded: false)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(file.lastPathComponent)
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                } label: {
                    HStack(spacing: 4) {
                        Text((path as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "magnifyingglass.circle")
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("在访达中显示 \(path)")
                .accessibilityLabel("在访达中显示 config.json")
                .accessibilityValue(path)
            }
            Spacer(minLength: 0)
            Button("检查配置", action: model.check)
            Button("编辑", action: model.edit)
                .help("使用默认编辑器打开 config.json")
        }
    }
}

private struct DashboardRow: View {
    @ObservedObject var model: Model
    let dashboard: WebDashboard
    @State private var confirmingRemoval = false

    var body: some View {
        let installed = model.installedDashboards.contains(dashboard)
        let selected = installed && model.activeDashboard == dashboard
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(dashboard.title)
                    if selected {
                        Text("默认")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(dashboard.subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if model.downloadingDashboard == dashboard {
                ProgressView().controlSize(.small)
                Text("下载中…").foregroundStyle(.secondary)
            } else if installed {
                if !selected {
                    Button("设为默认") { model.selectDashboard(dashboard) }
                } else if model.phase == .running {
                    Button("打开", action: model.openLocalDashboard)
                }
                Menu {
                    Button("更新", systemImage: "arrow.down.circle") { model.downloadDashboard(dashboard) }
                        .disabled(model.downloadingDashboard != nil)
                    Divider()
                    Button("删除…", systemImage: "trash", role: .destructive) { confirmingRemoval = true }
                } label: {
                    Label("\(dashboard.title) 的更多操作", systemImage: "ellipsis.circle")
                        .labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("管理 \(dashboard.title)")
            } else {
                Button("下载") { model.downloadDashboard(dashboard) }
                    .disabled(model.downloadingDashboard != nil)
            }
        }
        .alert("删除本地面板 \(dashboard.title)？", isPresented: $confirmingRemoval) {
            Button("删除", role: .destructive) { model.removeDashboard(dashboard) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除已下载的面板文件，保留 sing-box 配置。")
        }
    }
}
