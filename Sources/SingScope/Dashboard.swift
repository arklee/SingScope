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

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Label("SingScope", systemImage: "waveform.path.ecg").font(.title2.bold())
                Spacer()
                Circle().fill(
                    model.failed ? .red : model.demoMode ? .orange : model.source == nil ? .gray : .teal
                ).frame(width: 7)
                Text(model.label).foregroundStyle(.secondary)
                if model.demoMode {
                    Button("退出演示") { model.start() }
                }
                Button("配置与启动") {
                    model.showTunnel = !model.needsCleanup && (model.managed == nil || model.trial)
                    model.panel = true
                }
            }
            if model.source == nil && !model.demoMode {
                idle
            } else {
                monitor
            }
        }
        .padding(20).frame(minWidth: 760, minHeight: 540)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: dimension) { expanded = nil }
        .onChange(of: model.source) { resetList() }
        .onChange(of: model.demoMode) { resetList() }
        .onChange(of: model.failed) { frozen = nil }
        .sheet(isPresented: $model.panel) { ServicePanel(model: model) }
        .task(id: model.tunnel) {
            guard model.tunnel else { return }
            while !Task.isCancelled {
                if let report = try? await TunnelClient.send(.diagnostics), !Task.isCancelled {
                    model.recoveryReport = report
                }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    private func resetList() {
        frozen = nil
        expanded = nil
        query = ""
    }

    private var idle: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                VStack(alignment: .leading, spacing: 12) {
                    Text(model.working ? "正在检查内核" : "尚未连接内核").font(.system(size: 26, weight: .semibold))
                    Text("连接后可查看实时网速、各应用的流量和连接去向。").opacity(0.8)
                }
                Spacer()
                Image(systemName: "waveform.path.ecg").font(.system(size: 68, weight: .light))
                    .foregroundStyle(mint)
            }
            .padding(32).frame(maxWidth: .infinity, minHeight: 162)
            .foregroundStyle(.white)
            .background(
                LinearGradient(
                    colors: [
                        Color(red: 0.06, green: 0.15, blue: 0.19),
                        Color(red: 0.05, green: 0.27, blue: 0.29),
                    ], startPoint: .leading, endPoint: .trailing),
                in: RoundedRectangle(cornerRadius: 15))
            VStack(spacing: 18) {
                option("network", "主配置 · 本机试用与 TUN", "导入或编辑 tun.json。两种模式共用出站、分流和 DNS。", "导入 / 编辑", true)
                Divider()
                option("desktopcomputer", "独立内核", "使用独立的 config.json，或只读连接已有的 Clash API。", "高级设置", false)
            }.padding(22).background(.background, in: RoundedRectangle(cornerRadius: 12))
            if let message = model.message {
                Text(message).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
            }
            Spacer(minLength: 0)
            HStack {
                Text("查看模拟流量，无需连接服务器。").foregroundStyle(.secondary)
                Spacer()
                Button("离线演示") { model.start(simulate: true) }.disabled(model.needsCleanup)
            }
        }.disabled(model.working)
    }

    private func option(
        _ icon: String, _ title: String, _ info: String, _ action: String, _ tun: Bool
    ) -> some View {
        HStack(spacing: 16) {
            Image(systemName: icon).font(.title).frame(width: 32).foregroundStyle(.teal)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline)
                Text(info).foregroundStyle(.secondary)
            }
            Spacer()
            if tun {
                Button(action) {
                    model.showTunnel = true
                    model.panel = true
                }.buttonStyle(.borderedProminent)
            } else {
                Button(action) {
                    model.showTunnel = false
                    model.panel = true
                }
            }
        }
    }

    private var statusText: String {
        if model.tunnel {
            return model.recoveryReport.isEmpty
                ? "正在检查隧道" : model.recoveryReport.replacingOccurrences(of: "\n", with: " · ")
        }
        if model.trial { return "本机试用 · HTTP / SOCKS5 · 127.0.0.1:17890" }
        if model.demoMode { return "模拟数据 · 未连接代理" }
        return (model.managed == nil ? "只读采样" : "本机代理") + " · 仅统计经过此内核的流量"
    }

    @ViewBuilder private var monitor: some View {
        overview
        HStack {
            Picker("", selection: $dimension) {
                ForEach(Dimension.allCases, id: \.self) { Text($0.rawValue) }
            }.labelsHidden().pickerStyle(.segmented).frame(width: 255)
            Picker("统计", selection: $totals) {
                Text("速率").tag(false)
                Text("流量").tag(true)
            }.labelsHidden().pickerStyle(.segmented).frame(width: 112)
                .help("流量仅汇总当前活跃连接自建立以来的收发量")
            Spacer()
            Button {
                frozen = frozen == nil ? model.frame : nil
            } label: {
                Label(frozen == nil ? "暂停列表" : "继续刷新", systemImage: frozen == nil ? "pause" : "play.fill")
            }.disabled(model.frame == nil)
            TextField("搜索应用、域名、IP 或出口", text: $query)
                .textFieldStyle(.roundedBorder).frame(width: 220)
        }
        if let frame = frozen ?? model.frame {
            let rows = frame.rows(dimension, query: query, totals: totals)
            if rows.isEmpty {
                ContentUnavailableView(query.isEmpty ? "暂无活跃连接" : "没有匹配的连接", systemImage: "magnifyingglass")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            line(row)
                            Divider()
                        }
                    }
                }
            }
        } else if model.failed {
            ContentUnavailableView(
                "无法读取本机控制器", systemImage: "network.slash",
                description: Text(
                    model.tunnel
                        ? (model.recoveryReport.isEmpty ? "后台正在检查网络。" : model.recoveryReport)
                        : "请检查端口、密钥和 Clash API 设置。每 4 秒自动重试。"))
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
                    "累计下载", model.frame.map { bytes(Double($0.snapshot.downloadTotal)) } ?? "—",
                    .white.opacity(0.7))
                metric(
                    "累计上传", model.frame.map { bytes(Double($0.snapshot.uploadTotal)) } ?? "—",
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
                Text(model.failed ? "采样中断" : "现在")
            }.font(.caption).opacity(0.8)
        }.padding(18).foregroundStyle(.white).background(
            Color(red: 0.06, green: 0.15, blue: 0.19), in: RoundedRectangle(cornerRadius: 15))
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
                    }.font(.caption).textSelection(.enabled).padding(.leading, 22).padding(.bottom, 8)
                }
            }
        }
    }
}
