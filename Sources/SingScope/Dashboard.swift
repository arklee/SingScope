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

    @State private var order = RowOrder()
    @State private var pinIndex = 0

    init(model: Model) {
        self.model = model
        let args = CommandLine.arguments
        if args.contains("--preview-recent") {
            _dimension = State(initialValue: .recent)
            _expanded = State(initialValue: "closed-0")
            var byTime = RowOrder()
            byTime.select(.time)
            _order = State(initialValue: byTime)
        }
        if args.contains("--preview-detail") { _expanded = State(initialValue: "Safari") }
        if args.contains("--preview-totals") { _totals = State(initialValue: true) }
    }

    private var proxyBinding: Binding<Bool> {
        Binding(get: { model.proxyChecked }, set: { model.setSystemProxy($0) })
    }
    private var tunBinding: Binding<Bool> {
        Binding(get: { model.tunChecked }, set: { model.setTUN($0) })
    }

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

            switch model.selectedTab {
            case .traffic:
                trafficView
            case .settings:
                settingsView
            }
        }
        .frame(minWidth: 780, maxWidth: .infinity, minHeight: 500, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("SingScope")
        .navigationSubtitle(
            model.statusUnknown
                ? "助手状态待确认" : model.phase == .running ? "运行中 · \(model.modeBadge)" : model.phase.label
        )
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("", selection: $model.selectedTab) {
                    ForEach(MainTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 148)
            }

            if model.phase == .running {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("停止", action: model.stop).disabled(model.busy)
                    Menu {
                        Group {
                            Toggle("系统代理", isOn: proxyBinding)
                            Toggle("TUN 模式", isOn: tunBinding)
                            Divider()
                            Button("重启内核", action: model.start)
                            Button("重置所有连接") { model.connection() }
                        }.disabled(model.busy || model.statusUnknown)
                        Divider()
                        Button("打开 Web 面板", action: model.openLocalDashboard)
                        Button("查看内核日志…", action: model.showLogs)
                    } label: {
                        Label("更多", systemImage: "ellipsis.circle")
                    }
                    .help("更多操作")
                }
            }
        }
        .onChange(of: model.searchRequest) { searching = true }
        .onChange(of: dimension) {
            expanded = nil
            rows = []
            order = RowOrder()
            if recent { order.select(.time) }
        }
        .onChange(of: totals) { expanded = nil }
        .onChange(of: query) { expanded = nil }
        .onChange(of: model.frame?.snapshot.session) { old, new in
            guard let new else { return }
            if let previous = frozen?.snapshot.session ?? old, previous != new {
                frozen = nil
                expanded = nil
            }
        }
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
                .disabled(model.busy)
            } else if text.contains("恢复失败") || text.contains("备份") {
                Button("修复网络设置") { model.repairNetwork() }
                    .disabled(model.busy || model.phase == .running)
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
        .overlay(
            RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.25), lineWidth: 1))
    }

    private func infoBanner(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill").foregroundStyle(.secondary)
            Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer()
            if model.dashboardNeedsRestart && model.phase == .running {
                Button("重启生效") { model.start() }
                    .controlSize(.small).disabled(model.busy || model.statusUnknown)
            }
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

    // MARK: - Traffic

    @ViewBuilder private var trafficView: some View {
        if model.phase == .running {
            overviewBar
            controls
            Divider()
            if let frame = frozen ?? model.frame {
                connectionList(frame)
            } else {
                Spacer()
                ProgressView("正在读取流量…")
                Spacer()
            }
            Divider()
            statusBar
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
        } else if model.phase == .missing {
            ContentUnavailableView {
                Label("添加 sing-box 配置", systemImage: "doc.badge.plus")
            } description: {
                Text("导入已有的 config.json，或从直连模板开始编辑。")
            } actions: {
                Button("导入配置…", action: model.selectFile).buttonStyle(.borderedProminent)
                Button("新建直连模板", action: model.edit)
            }
        } else {
            VStack(alignment: .leading, spacing: 16) {
                Text("启动选项").font(.title2.weight(.semibold))
                VStack(spacing: 12) {
                    modeRow(tun: false)
                    Divider()
                    modeRow(tun: true)
                }
                .toggleStyle(.switch)
                .padding(16)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
                Text(
                    model.proxyChecked || model.tunChecked
                        ? "两种模式可同时开启。关闭窗口后，代理仍在菜单栏运行。"
                        : "仅在本机监听代理端口，需在应用内手动指定代理。"
                )
                .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button("检查配置", action: model.check)
                    Button("编辑配置", action: model.edit)
                    Spacer()
                    Button(model.startTitle, action: model.primary)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .frame(width: 438)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func modeRow(tun: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: tun ? "shield" : "network")
                .font(.title2).foregroundStyle(.secondary).frame(width: 24)
            Toggle(isOn: tun ? tunBinding : proxyBinding) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(tun ? "TUN 模式" : "系统代理").fontWeight(.medium)
                    Text(
                        tun
                            ? (model.helperReady
                                ? "通过虚拟网卡接管流量，按配置处理 DNS" : model.helperStatus == .outdated ? "需要更新后台助手" : "首次启用需安装后台助手")
                            : "为遵循系统代理设置的应用转发流量"
                    )
                    .font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.disabled(model.busy || model.statusUnknown)
    }

    private var recent: Bool { dimension == .recent }
    private var showBytes: Bool { totals || recent }
    private var controls: some View {
        HStack(spacing: 10) {
            Picker("分组", selection: $dimension) {
                ForEach(Monitor.Dimension.allCases, id: \.self) { Text($0.rawValue) }
            }.labelsHidden().pickerStyle(.segmented).frame(width: 292)
            if recent {
                Text("最多 200 条").font(.caption).foregroundStyle(.secondary)
            } else {
                Picker("显示", selection: $totals) {
                    Text("速率").tag(false)
                    Text(dimension == .app ? "本次运行" : "连接流量").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 132)
                    .help(dimension == .app ? "本次运行包含已经关闭的连接" : "连接流量只统计当前活跃连接")
            }
            Spacer(minLength: 0)
            Button {
                frozen = frozen == nil ? model.frame : nil
            } label: {
                Label(frozen == nil ? "暂停列表" : "继续列表", systemImage: frozen == nil ? "pause" : "play")
            }.disabled(frozen == nil && model.frame == nil)
                .help("仅暂停列表更新，网速与曲线继续刷新")
            TextField(dimension == .app && totals ? "搜索应用" : "搜索连接或规则", text: $query)
                .textFieldStyle(.roundedBorder).frame(minWidth: 130, maxWidth: 190).focused($searching)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private struct ListKey: Equatable {
        let sample: UUID, dimension: Monitor.Dimension, query: String, totals: Bool
        let order: RowOrder, expanded: String?, pinIndex: Int
    }

    private func connectionList(_ frame: Frame) -> some View {
        let key = ListKey(
            sample: frame.id, dimension: dimension, query: query, totals: showBytes,
            order: order, expanded: expanded, pinIndex: pinIndex)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                header(recent ? "目标" : dimension.rawValue, .name).padding(.leading, 42)
                Spacer()
                Text("出口").frame(width: 124, alignment: .leading)
                header(recent ? "关闭时间" : "连接", recent ? .time : .count).frame(width: 86, alignment: .trailing)
                header("下载", .download).frame(width: 98, alignment: .trailing)
                header("上传", .upload).frame(width: 98, alignment: .trailing)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Divider()
            if rows.isEmpty {
                ContentUnavailableView(
                    query.isEmpty
                        ? (recent ? "暂无关闭记录" : showBytes && dimension == .app ? "暂无流量" : "暂无活跃连接") : "没有匹配的记录",
                    systemImage: query.isEmpty ? (recent ? "clock" : "network") : "magnifyingglass"
                ).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            connectionRow(row)
                            Divider().padding(.leading, 54)
                        }
                    }
                }.id(dimension)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .controlBackgroundColor))
        .task(id: key) {
            let task = Task.detached(priority: .userInitiated) {
                frame.rows(
                    key.dimension, query: key.query, totals: key.totals, order: key.order,
                    pin: key.expanded.map { ($0, key.pinIndex) })
            }
            let result = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            guard !Task.isCancelled else { return }
            rows = result
            if let expanded, !rows.contains(where: { $0.id == expanded }) { self.expanded = nil }
        }
    }

    private func header(_ title: String, _ column: RowOrder.Column) -> some View {
        let selected = order.column == column
        return Button {
            expanded = nil
            order.select(column)
        } label: {
            HStack(spacing: 4) {
                Text(title)
                if selected {
                    Image(systemName: order.descending ? "chevron.down" : "chevron.up")
                        .font(.system(size: 9, weight: .semibold))
                }
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(selected ? (order.descending ? "降序" : "升序") : "未排序")
        .help("按" + title + "排序")
    }

    private var statusBar: some View {
        HStack(spacing: 10) {
            if let service = model.activeSystemProxyService {
                Text("系统代理 · " + service).lineLimit(1)
            } else if !model.runningWithTUN {
                Text("本机代理")
            }
            if model.runningWithTUN { Text("TUN") }
            Text("127.0.0.1:" + String(model.activeMixedPort)).textSelection(.enabled)
            Spacer()
            if frozen != nil { Text("列表已暂停").foregroundStyle(.primary) }
            if !model.runningWithTUN { Text("系统 DNS") }
            Text(model.networkStatus).lineLimit(1).help(model.networkStatus)
        }.font(.system(size: 11)).foregroundStyle(.secondary)
            .padding(.horizontal, 14).padding(.vertical, 6)
    }

    private var overviewBar: some View {
        HStack(spacing: 20) {
            Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 8) {
                GridRow {
                    statItem("下载", model.rate.map { Format.rate($0.down) } ?? "—", accent: true)
                    statItem("上传", model.rate.map { Format.rate($0.up) } ?? "—", accent: false)
                }
                GridRow {
                    statItem(
                        "活跃连接", model.frame.map { String($0.snapshot.connections?.count ?? 0) } ?? "—", accent: false)
                    statItem(
                        "本次运行",
                        model.frame.map {
                            Format.bytes(Double($0.snapshot.downloadTotal) + Double($0.snapshot.uploadTotal))
                        } ?? "—", accent: false)
                }
            }
            .frame(width: 250, alignment: .leading)

            Divider().frame(height: 68)
            VStack(spacing: 3) {
                HStack(spacing: 10) {
                    Text("最近 60 秒")
                    Text("↓ 下载").foregroundStyle(Color.accentColor)
                    Text("↑ 上传")
                    Spacer()
                    if let peak = model.points.map({ max($0.rate.down, $0.rate.up) }).max(), peak > 0 {
                        Text("峰值 " + Format.rate(peak)).monospacedDigit()
                    }
                }.font(.caption).foregroundStyle(.secondary)
                Chart(model.points) { point in
                    let x = 59 + point.id - (model.points.last?.id ?? 0)
                    AreaMark(x: .value("采样", x), y: .value("下载", point.rate.down), series: .value("片段", point.segment))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [Color.accentColor.opacity(0.16), Color.accentColor.opacity(0.0)],
                                startPoint: .top, endPoint: .bottom))
                    LineMark(
                        x: .value("采样", x), y: .value("下载", point.rate.down), series: .value("方向", "下载\(point.segment)")
                    )
                    .foregroundStyle(Color.accentColor)
                    .lineStyle(StrokeStyle(lineWidth: 1.4))
                    LineMark(
                        x: .value("采样", x), y: .value("上传", point.rate.up), series: .value("方向", "上传\(point.segment)")
                    )
                    .foregroundStyle(Color.secondary.opacity(0.8))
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

    // MARK: - Settings Tab (Native macOS Grouped Form)

    private var settingsView: some View {
        ScrollViewReader { scroll in
            Form {
                Section("通用") {
                    LoginItemToggle()
                    Toggle("打开时自动连接", isOn: $model.autoConnect)
                    Toggle("打开时隐藏主窗口", isOn: $model.hideOnLaunch)
                    Picker("菜单栏显示", selection: $model.barStyle) {
                        ForEach(MenuBarStyle.allCases, id: \.self) { Text($0.rawValue) }
                    }
                }
                Section(model.phase == .running ? "当前代理模式" : "启动时的代理模式") {
                    modeRow(tun: false)
                    modeRow(tun: true)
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
                            .disabled(model.busy)
                            if model.helperStatus != .notInstalled {
                                Button("卸载…") { model.uninstallHelper() }
                                    .controlSize(.small)
                                    .disabled(model.busy)
                            }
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

                Section("服务与诊断") {
                    LabeledContent("网络状态") {
                        Text(model.networkStatus.isEmpty ? model.phase.label : model.networkStatus)
                            .foregroundStyle(.secondary)
                        Button("修复网络设置") { model.repairNetwork() }
                            .disabled(model.busy || model.phase == .running || model.statusUnknown)
                            .help("停止后检查并恢复 SingScope 接管的系统代理与 DNS")
                    }

                    LabeledContent("内核日志") {
                        Button("查看日志…") { model.showLogs() }
                            .controlSize(.small)
                    }
                }
                Section {
                    DisclosureGroup("本地 Web 面板", isExpanded: $model.showWebPanels) {
                        ForEach(WebDashboard.allCases) { dash in dashboardRow(dash) }
                        Text("面板由本机 sing-box 托管，仅通过回环地址访问。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.id("panels")
                }
            }
            .formStyle(.grouped)
            .task(id: model.showWebPanels) {
                guard model.showWebPanels else { return }
                await Task.yield()
                scroll.scrollTo("panels", anchor: .bottom)
            }
        }
    }

    private func dashboardRow(_ dash: WebDashboard) -> some View {
        let isInstalled = model.installedDashboards.contains(dash)
        let isSelected = model.activeDashboard == dash && isInstalled
        let isDownloading = model.downloadingDashboard == dash

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(dash.title)
                    if isSelected {
                        Text("当前使用")
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                    } else if isInstalled {
                        Text("已下载")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(dash.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if isDownloading {
                ProgressView().controlSize(.small)
                Text("下载中…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if isInstalled {
                if !isSelected {
                    Button("设为默认") { model.selectDashboard(dash) }
                        .controlSize(.small)
                } else if model.phase == .running {
                    Button("打开") { model.openLocalDashboard() }
                        .controlSize(.small)
                }
                Button("更新") { model.downloadDashboard(dash) }
                    .controlSize(.small)
                    .disabled(model.downloadingDashboard != nil)
                Button("删除") { model.removeDashboard(dash) }
                    .controlSize(.small)
            } else {
                Button("下载") { model.downloadDashboard(dash) }
                    .controlSize(.small)
                    .disabled(model.downloadingDashboard != nil)
            }
        }
    }

    // MARK: - Connection Row

    private func connectionRow(_ row: Row) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                pinIndex = rows.firstIndex(where: { $0.id == row.id }) ?? 0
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

                    if recent || dimension == .connection, let flow = row.flows.first {
                        Text(flow.app).font(.callout).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle).layoutPriority(-1)
                    }
                    Spacer()

                    Text(row.outbound)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(row.outbound)
                        .frame(width: 124, alignment: .leading)
                    Text(row.closedAt.map { $0.formatted(date: .omitted, time: .standard) } ?? String(row.flows.count))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(width: 86, alignment: .trailing)

                    Text(showBytes ? Format.bytes(row.downloaded) : Format.rate(row.rate.down))
                        .font(.system(size: 12.5))
                        .foregroundStyle(.primary)
                        .frame(width: 98, alignment: .trailing)

                    Text(showBytes ? Format.bytes(row.uploaded) : Format.rate(row.rate.up))
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 98, alignment: .trailing)
                }
                .monospacedDigit()
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded == row.id {
                VStack(alignment: .leading, spacing: 4) {
                    if row.flows.isEmpty {
                        HStack {
                            Text("当前没有活跃连接").foregroundStyle(.secondary)
                            Button("查看最近关闭") {
                                query = row.name
                                dimension = .recent
                            }.buttonStyle(.link)
                        }.font(.callout)
                    }
                    ForEach(row.flows) { flow in
                        let rule = flow.rule ?? ""
                        let address = [
                            flow.host, flow.ip, flow.metadata.destinationPort.map { "端口 " + $0 } ?? "",
                            flow.metadata.network?.uppercased() ?? "",
                        ]
                        .filter { !$0.isEmpty }.joined(separator: " · ")
                        VStack(alignment: .leading, spacing: 3) {
                            Text(flow.app + " · " + address)
                            Text(
                                "规则  " + (rule.isEmpty ? "默认" : rule) + "    出口  "
                                    + (flow.outbound.isEmpty ? "—" : flow.outbound)
                            )
                            .foregroundStyle(.secondary)
                            HStack {
                                Text(
                                    "↓ \(Format.bytes(Double(flow.download)))   ↑ \(Format.bytes(Double(flow.upload)))")
                                if let when = row.closedAt { Text(when.formatted(date: .abbreviated, time: .standard)) }
                            }.foregroundStyle(.secondary).monospacedDigit()
                        }
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                        .contextMenu {
                            if !flow.host.isEmpty { Button("复制域名") { copy(flow.host) } }
                            if !flow.ip.isEmpty { Button("复制 IP") { copy(flow.ip) } }
                            if !flow.outbound.isEmpty { Button("复制出口链") { copy(flow.outbound) } }
                            if let rule = flow.rule, !rule.isEmpty { Button("复制规则") { copy(rule) } }
                            if row.closedAt == nil && frozen == nil {
                                Divider()
                                Button("断开连接") { model.connection(flow.id) }
                            }
                        }
                    }
                }
                .padding(.leading, 54)
                .padding(.trailing, 12)
                .padding(.bottom, 6)
            }
        }
    }

    @ViewBuilder private func rowLeadingIcon(_ row: Row) -> some View {
        if dimension == .app || dimension == .connection || recent,
            let bundle = row.bundle,
            FileManager.default.fileExists(atPath: bundle)
        {
            Image(nsImage: IconCache.icon(forAppBundlePath: bundle))
                .resizable()
                .frame(width: 16, height: 16)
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
