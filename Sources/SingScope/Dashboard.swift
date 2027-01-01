import Charts
import Monitor
import SwiftUI
import TunnelKit

struct Dashboard: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var model: Model
    @State private var dimension = Dimension.app
    @State private var query = ""
    @State private var totals = false
    @State private var frozen: Frame?
    @State private var expanded: String?
    private let mint = Color(red: 0.11, green: 0.81, blue: 0.72)
    private let gold = Color(red: 1, green: 0.72, blue: 0.36)

    @FocusState private var searching: Bool
    @State private var rows: [Row] = []

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 10) {
                Circle().fill(
                    model.phase == .running
                        ? .teal : model.phase == .recovering || model.error != nil ? .orange : .secondary
                ).frame(width: 8, height: 8)
                Text(model.phase.label).font(.headline)
                if model.phase.busy { ProgressView().controlSize(.small) }
                Spacer()
                Menu("配置") {
                    Button("编辑配置…") { model.edit() }.keyboardShortcut(",")
                    Button("检查配置") { model.check() }
                    Button("导入配置…") { model.selectFile() }
                    if model.canRestore { Button("恢复上一版…") { model.replace(with: nil) } }
                    Button("在 Finder 中显示") { NSWorkspace.shared.open(model.directory) }
                    Divider()
                    Button("刷新状态") { Task { await model.refresh() } }
                    if TunnelID.installed { Button("查看内核日志") { model.showLogs() } }
                }.fixedSize().disabled(model.phase.busy)
                if model.phase.active {
                    Button("重启 TUN") { model.start() }
                    Button("停止 TUN", action: model.primary).buttonStyle(.borderedProminent)
                }
            }
            if let error = model.error {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    ScrollView {
                        Text(error).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 76)
                    Button("编辑配置") { model.edit() }
                    Button {
                        model.error = nil
                    } label: {
                        Image(systemName: "xmark")
                    }.buttonStyle(.plain)
                }.padding(12).background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
            } else if let message = model.message {
                HStack {
                    Label(message, systemImage: "checkmark.circle").foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        model.message = nil
                    } label: {
                        Image(systemName: "xmark")
                    }.buttonStyle(.plain)
                }
            }
            if model.phase.active { monitor } else { idle }
        }
        .padding(20).frame(minWidth: 820, minHeight: 560)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: model.searchRequest) { searching = true }
        .onChange(of: dimension) { expanded = nil }
        .onChange(of: model.phase.active) {
            frozen = nil
            expanded = nil
            query = ""
            rows = []
        }
        .onChange(of: model.visible) { frozen = nil }
        .onChange(of: model.phase) { if model.phase == .recovering { frozen = nil } }
        .sheet(isPresented: Binding(get: { model.logs != nil }, set: { if !$0 { model.logs = nil } })) {
            VStack(alignment: .leading) {
                HStack {
                    Text("最近的内核输出").font(.headline)
                    Spacer()
                    Button("刷新") { model.showLogs() }
                    Button("完成") { model.logs = nil }.keyboardShortcut(.cancelAction)
                }
                ScrollView {
                    Text(model.logs ?? "").font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
            }.padding(20).frame(width: 720, height: 430)
        }
    }

    private var idle: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "waveform.path.ecg").font(.system(size: 44, weight: .medium))
                .foregroundStyle(.white).frame(width: 83, height: 83)
                .background(
                    LinearGradient(
                        colors: [
                            Color(red: 0.07, green: 0.47, blue: 0.44),
                            Color(red: 0.04, green: 0.18, blue: 0.22),
                        ], startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 21))
            VStack(spacing: 9) {
                Text(
                    model.phase == .missing
                        ? "添加 sing-box 配置" : model.phase.busy ? model.phase.label : "config.json"
                )
                .font(.system(size: 24, weight: .semibold))
                if let summary = model.summary {
                    Text(summary).foregroundStyle(.secondary)
                } else if model.phase == .missing {
                    Text("导入已有 JSON，或从直连模板开始编辑。").foregroundStyle(.secondary)
                }
            }
            if model.phase == .install || model.phase == .repair {
                Label("原生 TUN 需要安装配套的后台服务", systemImage: "lock.shield").foregroundStyle(.secondary)
            }
            if !model.phase.busy {
                Button(model.phase.action, action: model.primary).controlSize(.large).buttonStyle(
                    .borderedProminent)
                HStack(spacing: 18) {
                    Button(model.phase == .missing ? "新建直连配置" : "编辑配置", action: model.edit)
                    if model.phase != .missing { Button("导入配置…", action: model.selectFile) }
                    if model.phase == .install || model.phase == .repair {
                        Button("刷新状态") { Task { await model.refresh() } }
                    }
                }.buttonStyle(.link)
            }
            Spacer()
            Spacer().frame(height: 18)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(
            .background, in: RoundedRectangle(cornerRadius: 16))
    }

    private var statusText: String {
        model.recoveryReport.replacingOccurrences(of: "\n", with: " · ")
    }

    private struct ListKey: Equatable {
        let sample: UUID, dimension: Monitor.Dimension, query: String, totals: Bool
    }

    @ViewBuilder private var monitor: some View {
        overview
        HStack {
            Picker("", selection: $dimension) {
                ForEach(Dimension.allCases, id: \.self) { Text($0.rawValue) }
            }.labelsHidden().pickerStyle(.segmented).frame(width: 255)
            Picker("统计", selection: $totals) {
                Text("速率").tag(false)
                Text("活跃流量").tag(true)
            }.labelsHidden().pickerStyle(.segmented).frame(width: 130)
                .help("流量仅汇总当前活跃连接自建立以来的收发量")
            Spacer()
            Button {
                frozen = frozen == nil ? model.frame : nil
            } label: {
                Label(frozen == nil ? "暂停列表" : "继续刷新", systemImage: frozen == nil ? "pause" : "play.fill")
            }.disabled(model.frame == nil)
            TextField("搜索应用、域名、IP 或出口", text: $query)
                .textFieldStyle(.roundedBorder).frame(width: 202).focused($searching)
        }
        if let frame = frozen ?? model.frame {
            Group {
                if rows.isEmpty {
                    ContentUnavailableView(query.isEmpty ? "暂无活跃连接" : "没有匹配的连接", systemImage: "magnifyingglass")
                } else {
                    HStack {
                        Text(dimension.rawValue).padding(.leading, 24)
                        Spacer()
                        Text("出口").frame(width: 132, alignment: .leading)
                        Text("连接").frame(width: 65, alignment: .trailing)
                        Text("下载").frame(width: 122, alignment: .trailing)
                        Text("上传").frame(width: 122, alignment: .trailing)
                    }.font(.caption).foregroundStyle(.secondary)
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows) { row in
                                line(row)
                                Divider()
                            }
                        }
                    }
                }
            }.task(id: ListKey(sample: frame.id, dimension: dimension, query: query, totals: totals)) {
                let by = dimension
                let filter = query
                let sum = totals
                let result = await Task.detached { frame.rows(by, query: filter, totals: sum) }.value
                if !Task.isCancelled { rows = result }
            }
        } else if model.phase == .recovering {
            ContentUnavailableView("正在恢复网络", systemImage: "network.slash", description: Text(statusText))
        } else {
            Spacer()
            ProgressView()
            Spacer()
        }
        HStack {
            Text(statusText).lineLimit(1).help(statusText)
            Spacer()
            Text(frozen == nil ? (totals ? "仅汇总当前活跃连接 · 按流量排序" : "按总速率排序 · 点按查看连接") : "列表已暂停 · 总览仍在更新")
        }.font(.caption).foregroundStyle(.secondary)
    }

    private func metric(_ title: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).foregroundStyle(color).font(.callout.weight(.medium))
            Text(value).font(.system(size: 20, weight: .semibold, design: .rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.75)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var overview: some View {
        VStack(spacing: 12) {
            HStack {
                metric("↓ 下载", model.frame.map { bytes($0.rate.down) + "/s" } ?? "—", mint)
                metric("↑ 上传", model.frame.map { bytes($0.rate.up) + "/s" } ?? "—", gold)
                metric(
                    "活跃连接", model.frame.map { String($0.snapshot.connections?.count ?? 0) } ?? "—",
                    .white.opacity(0.7))
                metric(
                    "内核累计下载", model.frame.map { bytes(Double($0.snapshot.downloadTotal)) } ?? "—",
                    .white.opacity(0.7))
                metric(
                    "内核累计上传", model.frame.map { bytes(Double($0.snapshot.uploadTotal)) } ?? "—",
                    .white.opacity(0.7))
            }
            Chart(Array(model.points.enumerated()), id: \.offset) { i, point in
                let x = i + 60 - model.points.count
                AreaMark(x: .value("采样", x), y: .value("下载", point.down))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [mint.opacity(0.28), .clear], startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("采样", x), y: .value("下载", point.down), series: .value("方向", "下载"))
                    .foregroundStyle(mint)
                LineMark(x: .value("采样", x), y: .value("上传", point.up), series: .value("方向", "上传"))
                    .foregroundStyle(gold)
            }.chartXScale(domain: 0...59).chartXAxis(.hidden).chartYAxis(.hidden).frame(height: 95)
            HStack {
                Text("最近 60 次采样")
                Spacer()
                if let peak = model.points.map({ max($0.down, $0.up) }).max() {
                    Text("峰值 " + bytes(peak) + "/s").monospacedDigit()
                }
                Spacer()
                Text(model.phase == .recovering ? "采样中断" : "现在")
            }.font(.caption).opacity(0.8)
        }.padding(18).foregroundStyle(.white).background(
            Color(red: 0.06, green: 0.15, blue: 0.19), in: RoundedRectangle(cornerRadius: 15))
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func line(_ row: Row) -> some View {
        VStack(alignment: .leading) {
            Button {
                expanded = expanded == row.id ? nil : row.id
            } label: {
                HStack {
                    Image(systemName: expanded == row.id ? "chevron.down" : "chevron.right").frame(width: 15)
                    Text(row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    let exits = Set(row.flows.map(\.outbound).filter { !$0.isEmpty })
                    Text(exits.count > 1 ? "\(exits.count) 个出口" : exits.first ?? "—")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .frame(width: 132, alignment: .leading)
                    Text("\(row.flows.count) 条").foregroundStyle(.secondary).frame(
                        width: 65, alignment: .trailing)
                    Text("↓ " + (totals ? bytes(row.downloaded) : bytes(row.rate.down) + "/s"))
                        .foregroundStyle(scheme == .dark ? mint : Color(red: 0.01, green: 0.42, blue: 0.37))
                        .frame(width: 122, alignment: .trailing)
                    Text("↑ " + (totals ? bytes(row.uploaded) : bytes(row.rate.up) + "/s")).frame(
                        width: 122, alignment: .trailing)
                }.monospacedDigit().padding(.vertical, 11).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if expanded == row.id {
                LazyVStack(alignment: .leading) {
                    ForEach(row.flows) { flow in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(
                                [
                                    flow.app, flow.host, flow.ip, flow.metadata.destinationPort ?? "",
                                    flow.metadata.network ?? "", flow.outbound,
                                ].filter { !$0.isEmpty }.joined(separator: "  ·  "))
                            Text(
                                "↓ \(bytes(Double(flow.download)))   ↑ \(bytes(Double(flow.upload)))   \(flow.rule ?? "")"
                            ).foregroundStyle(.secondary)
                            Text(flow.metadata.processPath ?? "").foregroundStyle(.secondary)
                        }.contextMenu {
                            if !flow.host.isEmpty { Button("复制域名") { copy(flow.host) } }
                            if !flow.ip.isEmpty { Button("复制 IP") { copy(flow.ip) } }
                            Button("断开连接") { model.connection(flow.id) }
                        }.font(.caption).textSelection(.enabled).padding(.leading, 22).padding(.bottom, 8)
                    }
                }
            }
        }
    }
}
