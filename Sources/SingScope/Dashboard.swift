import AppKit
import Charts
import Monitor
import SwiftUI
import TunnelKit

@MainActor private enum IconCache {
    private static var cache: [String: NSImage] = [:]
    static func icon(forAppBundlePath path: String) -> NSImage {
        if let cached = cache[path] { return cached }
        let image = NSWorkspace.shared.icon(forFile: path)
        image.size = NSSize(width: 16, height: 16)
        cache[path] = image
        return image
    }
}

struct Dashboard: View {
    @ObservedObject var model: Model
    @State private var dimension = Dimension.app
    @State private var query = ""
    @State private var totals = false
    @State private var frozen: Frame?
    @State private var expanded: String?
    @State private var rows: [Row] = []
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let error = model.error {
                errorBanner(error)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 6)
            } else if let message = model.message {
                infoBanner(message)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 6)
            }

            if model.phase == .running {
                monitorView
            } else {
                settingsView
            }
        }
        .frame(minWidth: 780, minHeight: 500)
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("SingScope")
        .navigationSubtitle(model.phase == .running ? "运行中 · \(model.modeBadge)" : model.phase.label)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if model.phase == .running {
                    Toggle(
                        isOn: Binding(
                            get: { model.systemProxyEnabled },
                            set: { model.setSystemProxy($0) })
                    ) {
                        Label("系统代理", systemImage: "network")
                    }
                    .toggleStyle(.button)
                    .disabled(model.phase.busy)

                    Toggle(
                        isOn: Binding(
                            get: { model.tunEnabled },
                            set: { model.setTUN($0) })
                    ) {
                        Label("TUN", systemImage: "shield")
                    }
                    .toggleStyle(.button)
                    .disabled(model.phase.busy)

                    Menu {
                        Button("打开 \(model.selectedDashboard.title)") {
                            model.openWebDashboard()
                        }
                        Divider()
                        ForEach(WebDashboard.allCases) { dash in
                            Button {
                                model.openWebDashboard(dash)
                            } label: {
                                Text(dash.title)
                                if dash == model.selectedDashboard {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    } label: {
                        Label("Web 面板", systemImage: "safari")
                    }
                    .help("打开外部 Web 控制面板")
                }

                Menu {
                    Button("编辑配置 (config.json)") { model.edit() }.keyboardShortcut(",")
                    Button("检查配置") { model.check() }
                    Button("导入配置…") { model.selectFile() }
                    if model.canRestore {
                        Button("恢复上一版…") { model.replace(with: nil) }
                    }
                    Button("在 Finder 中显示") { NSWorkspace.shared.open(model.directory) }
                    Divider()
                    Button("查看内核日志…") { model.showLogs() }
                    Button(
                        model.helperStatus == .ready
                            ? "重新安装 TUN 助手…"
                            : (model.helperStatus == .outdated ? "更新 TUN 助手…" : "安装 TUN 助手…")
                    ) {
                        model.installHelper()
                    }
                    .disabled(model.helperBusy)
                    if model.helperStatus != .notInstalled {
                        Button("卸载 TUN 助手…") { model.uninstallHelper() }
                            .disabled(model.helperBusy)
                    }
                    Button("刷新状态") { Task { await model.refresh() } }
                } label: {
                    Label("更多", systemImage: "ellipsis.circle")
                }
                .disabled(model.phase.busy)

                if model.phase == .running {
                    Button {
                        model.start()
                    } label: {
                        Label("重启", systemImage: "arrow.clockwise")
                    }
                    .help("重启内核")

                    Button("停止", action: model.primary)
                        .buttonStyle(.borderedProminent)
                } else {
                    Button(model.phase.primaryTitle, action: model.primary)
                        .buttonStyle(.borderedProminent)
                        .disabled(model.phase.busy)
                }
            }
        }
        .onChange(of: model.searchRequest) { searching = true }
        .onChange(of: dimension) { expanded = nil }
        .onChange(of: model.phase) {
            frozen = nil
            expanded = nil
            query = ""
            rows = []
        }
        .onChange(of: model.visible) { frozen = nil }
        .sheet(isPresented: Binding(get: { model.logs != nil }, set: { if !$0 { model.logs = nil } })) {
            logSheet
        }
    }

    // MARK: - Banners

    private func errorBanner(_ text: String) -> some View {
        let isServiceIssue =
            text.contains("TUN 后台助手") || text.contains("特权服务") || text.contains("helper")
        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            ViewThatFits(in: .vertical) {
                Text(text)
                    .font(.system(size: 12))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ScrollView {
                    Text(text)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 80)
            }
            if isServiceIssue {
                Button(model.helperStatus == .outdated ? "更新助手…" : "安装助手…") {
                    model.installHelper()
                }
                .controlSize(.small)
                .disabled(model.helperBusy)
            } else {
                Button("编辑配置") { model.edit() }
                    .controlSize(.small)
            }
            Button("复制") { copy(text) }
                .controlSize(.small)
            Button {
                model.error = nil
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.25), lineWidth: 1))
    }

    private func infoBanner(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.secondary)
            Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer()
            Button {
                model.message = nil
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Idle View (Native macOS Grouped Form)

    private var settingsView: some View {
        Form {
            Section("代理模式") {
                Toggle(
                    isOn: Binding(
                        get: { model.systemProxyEnabled },
                        set: { model.setSystemProxy($0) })
                ) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("系统代理")
                        Text("监听 127.0.0.1:\(String(model.activeMixedPort)) · 无需管理员权限")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(model.phase.busy)

                HStack {
                    Toggle(
                        isOn: Binding(
                            get: { model.tunEnabled },
                            set: { model.setTUN($0) })
                    ) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("TUN 模式")
                            Text(
                                model.helperStatus == .ready
                                    ? "通过后台助手接管全局流量，无需每次输入密码"
                                    : (model.helperStatus == .outdated
                                        ? "后台助手版本或签名需更新"
                                        : "需先安装后台助手（仅需授权一次）")
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(model.phase.busy || model.helperBusy)

                    if model.helperStatus != .ready {
                        Button(model.helperStatus == .outdated ? "更新助手…" : "安装助手…") {
                            model.installHelper()
                        }
                        .controlSize(.small)
                        .disabled(model.helperBusy)
                    }
                }

                LabeledContent("当前状态") {
                    HStack(spacing: 10) {
                        if model.phase.busy { ProgressView().controlSize(.small) }
                        Text(model.phase.label)
                            .foregroundStyle(.secondary)
                        Button(model.phase.primaryTitle, action: model.primary)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                            .disabled(model.phase.busy)
                    }
                }
            }

            Section("配置文件") {
                LabeledContent("config.json") {
                    Text(
                        model.hasConfig
                            ? "~/Library/Application Support/SingScope/config.json"
                            : "尚未创建或导入"
                    )
                    .font(.system(.callout, design: model.hasConfig ? .monospaced : .default))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                }

                HStack {
                    Spacer()
                    Button(model.hasConfig ? "编辑…" : "新建直连模板", action: model.edit)
                    if model.hasConfig {
                        Button("检查配置", action: model.check)
                    }
                    Button("导入…", action: model.selectFile)
                    if model.canRestore {
                        Button("恢复上一版…") { model.replace(with: nil) }
                    }
                    Button("在 Finder 中显示") { NSWorkspace.shared.open(model.directory) }
                }
                .controlSize(.small)
            }

            Section("面板与服务") {
                Picker("外部 Web 面板", selection: $model.selectedDashboard) {
                    ForEach(WebDashboard.allCases) { dash in
                        Text(dash.title).tag(dash)
                    }
                }

                LabeledContent("内核日志") {
                    Button("查看日志…") { model.showLogs() }
                        .controlSize(.small)
                }

                LabeledContent("TUN 后台助手") {
                    HStack(spacing: 8) {
                        if model.helperBusy {
                            ProgressView().controlSize(.small)
                        }
                        Text(model.helperStatus.label)
                            .foregroundStyle(model.helperStatus == .outdated ? Color.orange : .secondary)
                        Button(
                            model.helperStatus == .ready
                                ? "重新安装…"
                                : (model.helperStatus == .outdated ? "更新…" : "安装…")
                        ) {
                            model.installHelper()
                        }
                        .controlSize(.small)
                        .disabled(model.helperBusy)
                        if model.helperStatus != .notInstalled {
                            Button("卸载…") { model.uninstallHelper() }
                                .controlSize(.small)
                                .disabled(model.helperBusy)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Running View (Activity Monitor Style)

    @ViewBuilder private var monitorView: some View {
        overviewBar

        HStack(spacing: 10) {
            Picker("", selection: $dimension) {
                ForEach(Dimension.allCases, id: \.self) { Text($0.rawValue) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 240)

            Picker("排序", selection: $totals) {
                Text("速率").tag(false)
                Text("流量").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 104)

            Spacer()

            Button {
                frozen = frozen == nil ? model.frame : nil
            } label: {
                Label(frozen == nil ? "暂停" : "继续", systemImage: frozen == nil ? "pause" : "play")
            }
            .controlSize(.small)
            .disabled(model.frame == nil)

            TextField("搜索", text: $query)
                .textFieldStyle(.roundedBorder)
                .frame(width: 180)
                .focused($searching)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)

        Divider()

        if let frame = frozen ?? model.frame {
            Group {
                if rows.isEmpty {
                    ContentUnavailableView(
                        query.isEmpty ? "暂无活跃连接" : "没有匹配的连接",
                        systemImage: query.isEmpty ? "network" : "magnifyingglass")
                } else {
                    VStack(spacing: 0) {
                        HStack(spacing: 8) {
                            Text(dimension.rawValue).padding(.leading, 38)
                            Spacer()
                            Text("出口").frame(width: 96, alignment: .leading)
                            Text("连接").frame(width: 48, alignment: .trailing)
                            Text("下载").frame(width: 98, alignment: .trailing)
                            Text("上传").frame(width: 98, alignment: .trailing)
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))

                        Divider()

                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(rows) { row in
                                    connectionRow(row)
                                    Divider().padding(.leading, 38)
                                }
                            }
                        }
                        .background(Color(nsColor: .controlBackgroundColor))
                    }
                }
            }
            .task(id: ListKey(sample: frame.id, dimension: dimension, query: query, totals: totals)) {
                let by = dimension
                let filter = query
                let sum = totals
                let result = await Task.detached { frame.rows(by, query: filter, totals: sum) }.value
                if !Task.isCancelled { rows = result }
            }
        } else {
            Spacer()
            ProgressView("正在读取流量…")
            Spacer()
        }

        Divider()

        HStack {
            Text(
                model.activeSystemProxyService.map {
                    "系统代理：\($0) (127.0.0.1:\(String(model.activeMixedPort)))"
                } ?? "本机代理：127.0.0.1:\(String(model.activeMixedPort))"
            )
            Spacer()
            Text(frozen == nil ? "点按行展开详情 · 右键复制或断开" : "列表已暂停")
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private struct ListKey: Equatable {
        let sample: UUID, dimension: Monitor.Dimension, query: String, totals: Bool
    }

    private var overviewBar: some View {
        HStack(spacing: 20) {
            Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 8) {
                GridRow {
                    statItem("下载", model.frame.map { Format.rate($0.rate.down) } ?? "—", accent: true)
                    statItem("上传", model.frame.map { Format.rate($0.rate.up) } ?? "—", accent: false)
                }
                GridRow {
                    statItem(
                        "活跃连接",
                        model.frame.map { String($0.snapshot.connections?.count ?? 0) } ?? "—",
                        accent: false)
                    statItem(
                        "累计流量",
                        model.frame.map { Format.bytes(Double($0.snapshot.downloadTotal + $0.snapshot.uploadTotal)) }
                            ?? "—",
                        accent: false)
                }
            }
            .frame(width: 250, alignment: .leading)

            Divider().frame(height: 68)

            VStack(spacing: 3) {
                HStack {
                    Text("最近 60 秒")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let peak = model.points.map({ max($0.down, $0.up) }).max(), peak > 0 {
                        Text("峰值 " + Format.rate(peak))
                            .font(.system(size: 10.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                Chart(Array(model.points.enumerated()), id: \.offset) { i, point in
                    let x = i + 60 - model.points.count
                    AreaMark(x: .value("采样", x), y: .value("下载", point.down))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [Color.accentColor.opacity(0.16), Color.accentColor.opacity(0.0)],
                                startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("采样", x), y: .value("下载", point.down), series: .value("方向", "下载"))
                        .foregroundStyle(Color.accentColor)
                        .lineStyle(StrokeStyle(lineWidth: 1.4))
                    LineMark(x: .value("采样", x), y: .value("上传", point.up), series: .value("方向", "上传"))
                        .foregroundStyle(Color.secondary.opacity(0.7))
                        .lineStyle(StrokeStyle(lineWidth: 1.1))
                }
                .chartXScale(domain: 0...59)
                .chartXAxis(.hidden)
                .chartYAxis {
                    AxisMarks(position: .trailing, values: .automatic(desiredCount: 2)) { _ in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                            .foregroundStyle(Color.primary.opacity(0.08))
                    }
                }
                .frame(height: 54)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(alignment: .bottom) { Divider() }
    }

    private func statItem(_ title: String, _ value: String, accent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(accent ? Color.accentColor : Color.primary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Connection Row

    private func connectionRow(_ row: Row) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                expanded = expanded == row.id ? nil : row.id
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: expanded == row.id ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 10)

                    rowLeadingIcon(row)

                    Text(row.name)
                        .font(.system(size: 13))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer()

                    let exits = Set(row.flows.map(\.outbound).filter { !$0.isEmpty })
                    Text(exits.count > 1 ? "\(exits.count) 个出口" : (exits.first ?? "—"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(width: 96, alignment: .leading)

                    Text("\(row.flows.count)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .trailing)

                    Text(totals ? Format.bytes(row.downloaded) : Format.rate(row.rate.down))
                        .font(.system(size: 12.5))
                        .foregroundStyle(.primary)
                        .frame(width: 98, alignment: .trailing)

                    Text(totals ? Format.bytes(row.uploaded) : Format.rate(row.rate.up))
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 98, alignment: .trailing)
                }
                .monospacedDigit()
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded == row.id {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(row.flows) { flow in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(
                                [
                                    flow.app,
                                    flow.host.isEmpty ? flow.ip : flow.host,
                                    flow.metadata.destinationPort.map { ":\($0)" } ?? "",
                                    flow.metadata.network?.uppercased() ?? "",
                                ]
                                .filter { !$0.isEmpty }
                                .joined(separator: " · ")
                            )
                            .font(.system(size: 11.5))

                            Text(
                                [
                                    "↓ \(Format.bytes(Double(flow.download)))",
                                    "↑ \(Format.bytes(Double(flow.upload)))",
                                    flow.outbound,
                                    flow.rule ?? "",
                                ]
                                .filter { !$0.isEmpty }
                                .joined(separator: " · ")
                            )
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 3)
                        .contextMenu {
                            if !flow.host.isEmpty { Button("复制域名") { copy(flow.host) } }
                            if !flow.ip.isEmpty { Button("复制 IP") { copy(flow.ip) } }
                            Divider()
                            Button("断开连接") { model.connection(flow.id) }
                        }
                        .textSelection(.enabled)
                    }
                }
                .padding(.leading, 38)
                .padding(.trailing, 12)
                .padding(.bottom, 6)
            }
        }
    }

    @ViewBuilder private func rowLeadingIcon(_ row: Row) -> some View {
        if dimension == .app || dimension == .connection,
            let bundle = row.flows.first?.appBundlePath,
            FileManager.default.fileExists(atPath: bundle)
        {
            Image(nsImage: IconCache.icon(forAppBundlePath: bundle))
                .resizable()
                .frame(width: 16, height: 16)
        } else {
            let symbol =
                switch dimension {
                case .app: "app"
                case .host: "globe"
                case .ip: "number"
                case .connection: "arrow.left.arrow.right"
                }
            Image(systemName: symbol)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
        }
    }

    // MARK: - Log Sheet

    private var logSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("内核日志").font(.headline)
                Spacer()
                Button("复制全部") { copy(model.logs ?? "") }
                Button("刷新") { model.showLogs() }
                Button("完成") { model.logs = nil }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                Text(model.logs ?? "")
                    .font(.system(size: 11.5, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .padding(10)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        }
        .padding(20)
        .frame(width: 720, height: 430)
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}
