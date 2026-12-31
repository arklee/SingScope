import SwiftUI
import Charts
import Monitor

struct Dashboard: View {
    @ObservedObject var model: Model
    @State private var dimension = Dimension.app
    @State private var query = ""
    @State private var config = false
    @State private var port = "9090"
    @State private var token = ""
    @State private var expanded: String?
    private let mint = Color(red: 0.11, green: 0.81, blue: 0.72)
    private let gold = Color(red: 1, green: 0.72, blue: 0.36)

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Label("SingScope", systemImage: "waveform.path.ecg").font(.title2.bold())
                Spacer()
                Circle().fill(model.failed ? .red : model.source == nil ? .orange : .teal).frame(width: 7)
                Text(model.label).foregroundStyle(.secondary)
                Button("数据源") { config = true }
            }
            overview
            HStack {
                Picker("", selection: $dimension) {
                    ForEach(Dimension.allCases, id: \.self) { Text($0.rawValue) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 300)
                Spacer()
                TextField("搜索应用、域名、IP 或出口", text: $query)
                    .textFieldStyle(.roundedBorder).frame(width: 220)
            }
            if let frame = model.frame {
                let rows = frame.rows(dimension, query: query)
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
                ContentUnavailableView("无法读取本机控制器", systemImage: "network.slash",
                    description: Text("请检查端口、密钥和 Clash API 设置。每 4 秒自动重试。"))
            } else { Spacer(); ProgressView(); Spacer() }
            HStack {
                Text(model.source == nil ? "模拟数据 · 未连接代理" : "只读采样 · 仅统计经过此内核的流量")
                Spacer()
                Text("按总速率排序 · 点按查看连接")
            }.font(.caption).foregroundStyle(.secondary)
        }
        .padding(20).frame(minWidth: 720, minHeight: 540)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: dimension) { expanded = nil }
        .sheet(isPresented: $config, onDismiss: { token = "" }) {
            VStack(alignment: .leading, spacing: 16) {
                Text("本机 sing-box").font(.title2.bold())
                Text("只读取 127.0.0.1 的 Clash API。密钥仅在本次会话中使用。")
                TextField("控制器端口", text: $port)
                SecureField("API 密钥", text: $token)
                HStack {
                    Button("离线演示") { model.start(); config = false }
                    Spacer()
                    Button("取消") { config = false }.keyboardShortcut(.cancelAction)
                    Button("连接") {
                        if let p = UInt16(port), p > 0 {
                            model.start(Controller(port: p, secret: token))
                            config = false
                        }
                    }.disabled((UInt16(port) ?? 0) == 0).keyboardShortcut(.defaultAction)
                }
            }.padding(24).frame(width: 420)
        }
    }

    private func metric(_ title: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).foregroundStyle(color).font(.callout.weight(.medium))
            Text(value).font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var overview: some View {
        VStack(spacing: 12) {
            HStack {
                metric("↓ 下载", model.frame.map { bytes($0.rate.down) + "/s" } ?? "—", mint)
                metric("↑ 上传", model.frame.map { bytes($0.rate.up) + "/s" } ?? "—", gold)
                metric("活跃连接", model.frame.map { String($0.snapshot.connections?.count ?? 0) } ?? "—", .white.opacity(0.7))
                metric("累计下载", model.frame.map { bytes(Double($0.snapshot.downloadTotal)) } ?? "—", .white.opacity(0.7))
            }
            Chart(Array(model.points.enumerated()), id: \.offset) { i, point in
                let x = i + 60 - model.points.count
                AreaMark(x: .value("采样", x), y: .value("下载", point.down))
                    .foregroundStyle(LinearGradient(colors: [mint.opacity(0.28), .clear], startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("采样", x), y: .value("下载", point.down), series: .value("方向", "下载")).foregroundStyle(mint)
                LineMark(x: .value("采样", x), y: .value("上传", point.up), series: .value("方向", "上传")).foregroundStyle(gold)
            }.chartXScale(domain: 0...59).chartXAxis(.hidden).chartYAxis(.hidden).frame(height: 95)
            HStack { Text("最近 60 次采样"); Spacer(); Text("现在") }.font(.caption).opacity(0.65)
        }.padding(18).foregroundStyle(.white).background(Color(red: 0.06, green: 0.15, blue: 0.19), in: RoundedRectangle(cornerRadius: 15))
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
                    Text("\(row.flows.count) 条").foregroundStyle(.secondary)
                    Text("↓ " + bytes(row.rate.down) + "/s").foregroundStyle(.teal).frame(width: 122, alignment: .trailing)
                    Text("↑ " + bytes(row.rate.up) + "/s").frame(width: 122, alignment: .trailing)
                }.monospacedDigit().padding(.vertical, 11).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if expanded == row.id {
                ForEach(row.flows) { flow in
                    VStack(alignment: .leading, spacing: 4) {
                        Text([flow.app, flow.host, flow.ip, flow.metadata.destinationPort ?? "", flow.metadata.network ?? "", flow.outbound].filter { !$0.isEmpty }.joined(separator: "  ·  "))
                        Text("↓ \(bytes(Double(flow.download)))   ↑ \(bytes(Double(flow.upload)))   \(flow.rule ?? "")").foregroundStyle(.secondary)
                        Text(flow.metadata.processPath ?? "").foregroundStyle(.secondary)
                    }.font(.caption).textSelection(.enabled).padding(.leading, 22).padding(.bottom, 8)
                }
            }
        }
    }
}
