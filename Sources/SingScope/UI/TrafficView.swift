import AppKit
import Charts
import Monitor
import SwiftUI

@MainActor private enum IconCache {
    private static var cache: [String: NSImage] = [:]
    static func icon(forAppBundlePath path: String) -> NSImage {
        if let cached = cache[path] { return cached }
        let image = NSWorkspace.shared.icon(forFile: path)
        image.size = NSSize(width: 18, height: 18)
        cache[path] = image
        return image
    }
}

struct TrafficView: View {
    @ObservedObject var model: Model
    @ObservedObject var uiState: TrafficUIState

    @State private var detailWidth: CGFloat = 800
    private var recent: Bool { uiState.dimension == .recent }
    private var compact: Bool { detailWidth < 560 }
    // Leave room for the time column in the narrowest inspector layout.
    private var transferWidth: CGFloat {
        if compact { return recent ? 65 : 78 }
        return detailWidth < 680 ? 84 : 102
    }

    var body: some View {
        if model.phase == .running {
            VStack(spacing: 0) {
                TrafficOverview(model: model, compact: compact)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)

                scopeBar
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)

                if let frame = uiState.frozen ?? model.frame {
                    connectionList(frame)
                } else {
                    ProgressView("正在读取流量…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                statusBar
            }
            .onGeometryChange(for: CGFloat.self) {
                $0.size.width
            } action: {
                detailWidth = $0
            }
        } else if model.statusUnknown {
            ContentUnavailableView {
                Label("助手状态待确认", systemImage: "exclamationmark.triangle")
            } description: {
                Text("确认隧道状态后再启动代理。")
            } actions: {
                Button("刷新状态") { Task { await model.refresh() } }
            }
        } else if model.busy {
            ProgressView(model.phase.busy ? model.phase.primaryTitle : "正在更新服务…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            startView
        }
    }

    private var startView: some View {
        let missing = model.phase == .missing
        return VStack(spacing: 16) {
            Image(systemName: missing ? "doc.badge.plus" : "waveform.circle.fill")
                .font(.system(size: 56))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color.accentColor)
            VStack(spacing: 6) {
                Text(missing ? "添加 sing-box 配置" : "SingScope 已就绪")
                    .font(.title2.weight(.semibold))
                Text(missing ? "导入 config.json，或从直连模板开始编辑。" : "启动后可在这里查看实时流量和连接。")
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                if missing {
                    Button("新建直连模板", action: model.edit)
                } else {
                    Button("检查配置", action: model.check)
                }
                Button(missing ? "导入配置…" : model.startTitle, action: model.primary)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var scopeBar: some View {
        HStack(spacing: 12) {
            Picker("分组", selection: $uiState.dimension) {
                ForEach(Monitor.Dimension.allCases, id: \.self) { Text($0.rawValue) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(maxWidth: 314)

            Spacer(minLength: 0)
            if recent {
                Text("最多 200 条")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            } else {
                Picker("指标", selection: $uiState.totals) {
                    Text("实时速率").tag(false)
                    Text(uiState.dimension == .app ? "本次运行" : "连接流量").tag(true)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .help(uiState.dimension == .app ? "本次运行包含已经关闭的连接" : "连接流量只统计当前活跃连接")
            }
        }
        .controlSize(.regular)
    }

    private struct ListKey: Equatable {
        let sample: UUID, dimension: Monitor.Dimension, query: String, totals: Bool
        let order: RowOrder, selected: String?, pinIndex: Int
    }

    private func connectionList(_ frame: Frame) -> some View {
        let key = ListKey(
            sample: frame.id, dimension: uiState.dimension, query: uiState.query, totals: uiState.showBytes,
            order: uiState.order, selected: uiState.pinnedRowID, pinIndex: uiState.pinIndex)
        return connectionTable
            .tableStyle(.inset(alternatesRowBackgrounds: false))
            .environment(\.defaultMinListRowHeight, recent || uiState.dimension == .connection ? 40 : 30)
            .id(uiState.dimension)
            .overlay {
                if uiState.rows.isEmpty {
                    emptyList.allowsHitTesting(false)
                }
            }
            .task(id: key) {
                let task = Task.detached(priority: .userInitiated) {
                    frame.rows(
                        key.dimension, query: key.query, totals: key.totals, order: key.order,
                        pin: key.selected.map { ($0, key.pinIndex) })
                }
                let result = await withTaskCancellationHandler {
                    await task.value
                } onCancel: {
                    task.cancel()
                }
                guard !Task.isCancelled else { return }
                uiState.rows = result
                if uiState.selectedRowID != nil && uiState.selectedRow == nil {
                    uiState.selectedRowID = nil
                }
            }
    }

    private var emptyList: some View {
        if !uiState.query.isEmpty {
            return ContentUnavailableView("没有匹配的记录", systemImage: "magnifyingglass")
        }
        if recent { return ContentUnavailableView("暂无关闭记录", systemImage: "clock") }
        let cumulative = uiState.showBytes && uiState.dimension == .app
        return ContentUnavailableView(cumulative ? "暂无流量" : "暂无活跃连接", systemImage: "network")
    }

    @ViewBuilder private var connectionTable: some View {
        let selection = Binding(get: { uiState.selectedRowID }, set: uiState.selectRow)
        // Conditional columns in a single Table require macOS 14.4.
        if compact {
            Table(uiState.rows, selection: selection, sortOrder: $uiState.sortOrder) {
                nameColumn
                transferColumns
            }
        } else {
            Table(uiState.rows, selection: selection, sortOrder: $uiState.sortOrder) {
                nameColumn
                TableColumn("出口") { row in
                    Text(row.outbound)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(row.outbound)
                }
                .width(min: 84, max: 152)
                transferColumns
            }
        }
    }

    private var nameColumn: some TableColumnContent<Row, KeyPathComparator<Row>> {
        TableColumn(recent ? "目标" : uiState.dimension.rawValue, value: \Row.name) { row in
            rowLabel(row)
        }
        .width(min: 90)
    }

    @TableColumnBuilder<Row, KeyPathComparator<Row>>
    private var transferColumns: some TableColumnContent<Row, KeyPathComparator<Row>> {
        TableColumn(
            recent ? "关闭时间" : "连接",
            sortUsing: recent
                ? KeyPathComparator(\Row.closedAt, order: .reverse)
                : KeyPathComparator(\Row.flows.count, order: .reverse)
        ) { row in
            Text(row.closedAt?.formatted(date: .omitted, time: .standard) ?? String(row.flows.count))
                .monospacedDigit()
                .lineLimit(1)
        }
        .width(recent ? 80 : detailWidth < 680 ? 48 : 70)
        .alignment(.trailing)
        TableColumn("下载", sortUsing: KeyPathComparator(\Row.downloaded, order: .reverse)) { row in
            trafficValue(row.downloaded, rate: row.rate.down)
        }
        .width(transferWidth)
        .alignment(.trailing)
        TableColumn("上传", sortUsing: KeyPathComparator(\Row.uploaded, order: .reverse)) { row in
            trafficValue(row.uploaded, rate: row.rate.up)
        }
        .width(transferWidth)
        .alignment(.trailing)
    }

    private func rowLabel(_ row: Row) -> some View {
        HStack(spacing: 8) {
            rowLeadingIcon(row, dimension: uiState.dimension)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.name)
                    .help(row.name)
                if recent || uiState.dimension == .connection, let app = row.flows.first?.app {
                    Text(app)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
        }
    }

    private func trafficValue(_ bytes: Double, rate: Double) -> some View {
        Text(uiState.showBytes ? Format.bytes(bytes) : Format.rate(rate))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.9)
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            Text("127.0.0.1:\(String(model.activeMixedPort))")
                .monospacedDigit()
                .textSelection(.enabled)
                .fixedSize()
            if !compact, let service = model.activeSystemProxyService {
                Text(service)
            } else if model.activeSystemProxyService == nil && !model.runningWithTUN {
                Text("本机代理")
            }
            Spacer(minLength: 0)
            Text(model.networkStatus)
                .help(model.networkStatus)
        }
        .lineLimit(1)
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .overlay(alignment: .top) { Divider() }
    }
}

private struct TrafficOverview: View {
    @ObservedObject var model: Model
    let compact: Bool

    var body: some View {
        let snapshot = model.frame?.snapshot
        HStack(spacing: compact ? 12 : 24) {
            Grid(alignment: .leading, horizontalSpacing: compact ? 10 : 20, verticalSpacing: 12) {
                GridRow {
                    metric("下载速率", model.rate.map { Format.rate($0.down) }, color: .blue, symbol: "arrow.down")
                    metric("上传速率", model.rate.map { Format.rate($0.up) }, color: .indigo, symbol: "arrow.up")
                }
                GridRow {
                    metric("活跃连接", snapshot.map { String($0.connections?.count ?? 0) })
                    metric(
                        "本次流量", snapshot.map { Format.bytes(Double($0.downloadTotal) + Double($0.uploadTotal)) })
                }
            }
            .frame(width: compact ? 194 : 242)

            VStack(spacing: 8) {
                HStack {
                    Text("最近 60 秒")
                    Spacer(minLength: 4)
                    if let peak = model.points.map({ max($0.rate.down, $0.rate.up) }).max(), peak > 0 {
                        Text("峰值 \(Format.rate(peak))")
                            .monospacedDigit()
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                chart
            }
            .frame(height: 92)
        }
    }

    private func metric(_ title: String, _ value: String?, color: Color = .primary, symbol: String? = nil)
        -> some View
    {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 3) {
                if let symbol {
                    Image(systemName: symbol)
                        .fontWeight(.semibold)
                        .foregroundStyle(color)
                }
                Text(title).foregroundStyle(.secondary)
            }
            .font(.callout)
            Text(value ?? "—")
                .font(compact || symbol == nil ? .headline : .title2.weight(.semibold))
                .foregroundStyle(color)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var chart: some View {
        let end = model.points.last?.id ?? 0
        return Chart(model.points) { point in
            let x = 59 + point.id - end
            AreaMark(
                x: .value("采样", x),
                y: .value("下载", point.rate.down),
                series: .value("片段", point.segment),
                stacking: .unstacked
            )
            .interpolationMethod(.monotone)
            .foregroundStyle(
                LinearGradient(
                    colors: [.blue.opacity(0.20), .blue.opacity(0.02)],
                    startPoint: .top, endPoint: .bottom))
            LineMark(
                x: .value("采样", x), y: .value("下载", point.rate.down),
                series: .value("方向", "下载\(point.segment)")
            )
            .interpolationMethod(.monotone)
            .foregroundStyle(Color.blue)
            .lineStyle(StrokeStyle(lineWidth: 1.8))
            LineMark(
                x: .value("采样", x), y: .value("上传", point.rate.up),
                series: .value("方向", "上传\(point.segment)")
            )
            .interpolationMethod(.monotone)
            .foregroundStyle(Color.indigo)
            .lineStyle(StrokeStyle(lineWidth: 1.5))
        }
        .chartXScale(domain: 0...59)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 3)) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(Color.primary.opacity(0.12))
            }
        }
    }
}

@ViewBuilder @MainActor func rowLeadingIcon(_ row: Row, dimension: Monitor.Dimension) -> some View {
    if dimension == .app || dimension == .connection || dimension == .recent,
        let bundle = row.bundle,
        FileManager.default.fileExists(atPath: bundle)
    {
        Image(nsImage: IconCache.icon(forAppBundlePath: bundle))
            .resizable()
            .frame(width: 18, height: 18)
    } else {
        let symbol =
            switch dimension {
            case .app: "macwindow"
            case .host: "globe"
            case .ip: "number"
            case .connection: "arrow.left.arrow.right"
            case .recent: "clock"
            }
        Image(systemName: symbol)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(width: 18, height: 18)
    }
}
