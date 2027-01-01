import Monitor
import SwiftUI

struct ConnectionInspectorView: View {
    @ObservedObject var model: Model
    @ObservedObject var uiState: TrafficUIState

    var body: some View {
        if let row = uiState.selectedRow {
            VStack(spacing: 0) {
                summary(row)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if row.flows.isEmpty {
                            VStack(spacing: 8) {
                                Text("当前没有活跃连接")
                                    .foregroundStyle(.secondary)
                                Button("查看最近关闭") {
                                    uiState.query = row.name
                                    uiState.dimension = .recent
                                }
                                .buttonStyle(.link)
                            }
                            .font(.callout)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 24)
                        }
                        ForEach(row.flows) { flow in
                            VStack(spacing: 0) {
                                if flow.id != row.flows.first?.id { Divider() }
                                connection(flow, in: row)
                                    .padding(.vertical, 12)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .id(row.id)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            ContentUnavailableView(
                "未选择连接",
                systemImage: "sidebar.right",
                description: Text("选择一行查看目标地址、规则和流量。")
            )
        }
    }

    private func summary(_ row: Row) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                rowLeadingIcon(row, dimension: uiState.dimension)
                    .accessibilityHidden(true)
                Text(row.name)
                    .font(.headline)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(row.name)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    if row.closedAt != nil {
                        Text("已关闭")
                    } else if !row.flows.isEmpty {
                        Text("\(row.flows.count) 个活跃连接")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize()
            }
            HStack(spacing: 12) {
                statistic("下载", uiState.showBytes ? Format.bytes(row.downloaded) : Format.rate(row.rate.down))
                statistic("上传", uiState.showBytes ? Format.bytes(row.uploaded) : Format.rate(row.rate.up))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func statistic(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(.body.weight(.medium))
                .monospacedDigit()
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func connection(_ flow: Flow, in row: Row) -> some View {
        let title = uiState.dimension == .app ? flow.target : flow.app
        let transport = [flow.metadata.network?.uppercased(), flow.metadata.destinationPort]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        let rule = flow.rule ?? ""
        let outbound = flow.outbound
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.body.weight(.medium))
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(title)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !transport.isEmpty {
                    Text(transport)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .fixedSize()
                        .textSelection(.enabled)
                }
            }

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 5) {
                if !flow.host.isEmpty && flow.host != row.name && flow.host != title {
                    field("域名", flow.host)
                }
                if !flow.ip.isEmpty && flow.ip != row.name && flow.ip != title {
                    field("IP", flow.ip)
                }
                field("规则", rule.isEmpty ? "默认" : rule)
                field("出口", outbound.isEmpty ? "—" : outbound)
                if !uiState.showBytes || row.flows.count > 1 || uiState.dimension == .app {
                    field(
                        "流量", "↓ \(Format.bytes(Double(flow.download)))   ↑ \(Format.bytes(Double(flow.upload)))")
                }
                if let closedAt = row.closedAt {
                    field("关闭", closedAt.formatted(date: .abbreviated, time: .standard))
                }
            }
            .font(.callout)

            HStack {
                if !flow.host.isEmpty || !flow.ip.isEmpty || !outbound.isEmpty || !rule.isEmpty {
                    Menu("复制") { copyActions(flow) }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                }
                Spacer()
                if row.closedAt == nil && uiState.frozen == nil && model.frame != nil {
                    Button("断开", role: .destructive) { model.connection(flow.id) }
                }
            }
            .controlSize(.small)
        }
        .contentShape(Rectangle())
        .contextMenu { copyActions(flow) }
    }

    private func field(_ key: String, _ value: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(key)
                .foregroundStyle(.secondary)
                .fixedSize()
            Text(value)
                .monospacedDigit()
                .lineLimit(3)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(value)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func copyActions(_ flow: Flow) -> some View {
        if !flow.host.isEmpty { Button("复制域名") { copyToClipboard(flow.host) } }
        if !flow.ip.isEmpty { Button("复制 IP") { copyToClipboard(flow.ip) } }
        if !flow.outbound.isEmpty { Button("复制出口链") { copyToClipboard(flow.outbound) } }
        if let rule = flow.rule, !rule.isEmpty { Button("复制规则") { copyToClipboard(rule) } }
    }
}
