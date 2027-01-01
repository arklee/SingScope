import AppKit
import Foundation
import Monitor
import Testing

@testable import SingScope
@testable import TunnelKit

@Test func phaseLabelsAndActions() {
    #expect(CorePhase.running.primaryTitle == "停止" && CorePhase.running.active)
    #expect(CorePhase.ready.primaryTitle == "启动" && !CorePhase.ready.active)
    #expect(CorePhase.missing.primaryTitle == "导入配置…")
    #expect(CorePhase.starting.busy && CorePhase.stopping.busy)
}

@MainActor @Test func readyWithoutHelperInstalled() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let suite = "SingScope.Test." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let store = ConfigStore(directory: directory, binary: URL(fileURLWithPath: "/bin/false"))
    let webUI = WebUIManager(baseDirectory: directory)
    let model = Model(
        store: store,
        systemProxy: SystemProxyManager(backupURL: directory.appending(path: "backup.json")),
        webUI: webUI,
        helperStatusProvider: { .notInstalled },
        defaults: defaults)
    await model.refresh()
    #expect(model.phase == .missing)
    #expect(model.helperStatus == .notInstalled)

    _ = try await store.editableFile()
    await model.refresh()
    // Even without the privileged TUN helper installed, users can start immediately in system-proxy mode.
    #expect(model.phase == .ready)
    #expect(model.hasConfig)
    #expect(model.modeBadge == "已停止")
}

@MainActor @Test func toggleSystemProxyAndTabs() async throws {
    let suite = "SingScope.Test." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let model = Model(helperStatusProvider: { .ready }, defaults: defaults)
    #expect(model.selectedTab == .traffic)
    #expect(model.systemProxyEnabled == true)
    #expect(model.tunEnabled == false)
    model.setSystemProxy(false)
    #expect(model.systemProxyEnabled == false)
    model.setTUN(true)
    #expect(model.tunEnabled == true)
    model.selectedTab = .settings
    #expect(model.selectedTab == .settings)
}

@MainActor @Test func invalidEditCannotSwitchOffLiveTunnel() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = "SingScope.Test." + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer {
        try? FileManager.default.removeItem(at: dir)
        prefs.removePersistentDomain(forName: suite)
    }
    let store = ConfigStore(directory: dir, binary: URL(fileURLWithPath: "/bin/false"))
    let file = try await store.editableFile()
    try Data("{".utf8).write(to: file)
    let model = Model(
        store: store, systemProxy: SystemProxyManager(backupURL: dir.appending(path: "proxy.json")),
        webUI: WebUIManager(baseDirectory: dir), helperStatusProvider: { .ready },
        send: { _ in throw TunnelError("模拟助手通信失败") }, defaults: prefs)
    model.preview(.running)
    model.setTUN(false)
    for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.phase == .running)
    #expect(model.tunEnabled && model.tunChecked && model.runningWithTUN)
    #expect(model.error != nil)
    await model.refresh()
    #expect(model.phase == .running)
    #expect(model.statusUnknown && model.tunChecked)
    #expect(await model.cleanupBeforeTerminate() == false)
    #expect(model.statusUnknown && model.phase == .running)
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["SINGSCOPE_WINDOW_PORT"] != nil))
func windowSampling() async throws {
    guard let value = ProcessInfo.processInfo.environment["SINGSCOPE_WINDOW_PORT"],
        let port = UInt16(value)
    else { return }
    let model = Model(helperStatusProvider: { .notInstalled })
    model.visible = true
    model.attach(Controller(port: port, secret: "test"), secret: "test")
    defer { model.detach() }
    for _ in 0..<80 where model.frame == nil { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.frame != nil)
    model.visible = false
    for _ in 0..<80 where model.rate?.down != 1024 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.rate?.down == 1024)
    #expect(model.points.last?.rate.down == 1024)
    model.visible = true
    for _ in 0..<80 where model.frame == nil { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.frame != nil)
    #expect(model.points.last?.rate.down == 1024)
    model.detach()
    #expect(model.points.isEmpty)
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["SINGSCOPE_CHECK"] != nil))
func localSessionRecoversAfterRealChildExit() async throws {
    let bin = URL(
        fileURLWithPath: try #require(ProcessInfo.processInfo.environment["SINGSCOPE_CHECK"]))
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = "SingScope.Test." + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer {
        try? FileManager.default.removeItem(at: dir)
        prefs.removePersistentDomain(forName: suite)
    }
    let core = LocalCore(binary: bin, directory: dir)
    let store = ConfigStore(directory: dir, binary: bin)
    let model = Model(
        store: store, localCore: core,
        systemProxy: SystemProxyManager(backupURL: dir.appending(path: "proxy.json")),
        webUI: WebUIManager(baseDirectory: dir), helperStatusProvider: { .notInstalled },
        makeNetworkWatch: { NetworkWatch(link: TestLink()) }, defaults: prefs)
    model.setSystemProxy(false)
    let port = try TunnelGuard.pickFreePort(preferred: 32962, fallbackRange: 32963...33002)
    let file = try await store.editableFile()
    let json = """
        {"inbounds":[{"type":"mixed","listen":"127.0.0.1","listen_port":\(port)}],"outbounds":[{"type":"direct","tag":"direct"}]}
        """
    try Data(json.utf8).write(to: file)
    do {
        await model.refresh()
        model.start()
        for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
        let original = try #require(await core.process)
        let api = Controller(port: model.activeControllerPort, secret: await core.activeSecret)
        try Data("{invalid edit".utf8).write(to: file)
        original.terminate()
        for _ in 0..<140 {
            try await Task.sleep(for: .milliseconds(100))
            if let running = await core.process, running !== original, await api.alive() { break }
        }
        let recovered = await core.process
        #expect(recovered !== original)
        #expect(await api.alive())
        #expect(model.phase == .running && !model.proxyChecked && !model.runningWithTUN)
        #expect(await model.cleanupBeforeTerminate() == true)
        #expect(await core.hasSession == false)
        #expect(await api.alive() == false)
    } catch {
        _ = await model.cleanupBeforeTerminate()
        throw error
    }
}

private struct TestLink: LinkSource {
    var time: Double { ProcessInfo.processInfo.systemUptime }
    var uptime: Double { time }
    var generation: Int { 0 }
    func fingerprint() -> String? { "test-link" }
}

@MainActor @Test func launchPreferencesAndHelperGating() throws {
    let suite = "SingScope.Test." + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let model = Model(helperStatusProvider: { .ready }, defaults: prefs)
    model.phase = .ready
    #expect(!model.shouldAutoConnect && model.shouldShowOnLaunch && model.barStyle == .both)
    #expect(model.startTitle == "启动系统代理")
    model.setTUN(true)
    #expect(model.startTitle == "启动系统代理与 TUN")
    model.setSystemProxy(false)
    #expect(model.startTitle == "启动 TUN")
    model.autoConnect = true
    model.hideOnLaunch = true
    model.barStyle = .speeds
    let next = Model(defaults: prefs)
    next.phase = .ready
    #expect(next.barStyle == .speeds && next.tunEnabled && next.autoConnect && next.hideOnLaunch)
    next.helperStatus = .outdated
    #expect(!next.shouldAutoConnect && next.shouldShowOnLaunch)
    next.helperStatus = .ready
    #expect(next.shouldAutoConnect && !next.shouldShowOnLaunch)
    next.statusUnknown = true
    #expect(!next.shouldAutoConnect && next.shouldShowOnLaunch)
    next.statusUnknown = false
    next.phase = .running
    #expect(!next.shouldAutoConnect && !next.shouldShowOnLaunch)
    next.phase = .missing
    #expect(!next.shouldAutoConnect && next.shouldShowOnLaunch)
    next.phase = .ready
    next.setTUN(false)
    #expect(next.startTitle == "启动本机代理")
    next.error = "test"
    #expect(!next.shouldAutoConnect && next.shouldShowOnLaunch)
}

@MainActor @Test func fixedMenuWidths() {
    var rate = Rate()
    rate.down = 999_000_000
    rate.up = 18_300
    for style in MenuBarStyle.allCases {
        let first = MenuBarRenderer.image(style: style, running: true, error: false, rate: nil)
        let next = MenuBarRenderer.image(style: style, running: true, error: true, rate: rate)
        #expect(first.size == next.size && first.isTemplate)
        let stopped = MenuBarRenderer.image(style: style, running: false, error: false, rate: nil)
        #expect(stopped.size.width > 0)
    }
}

@MainActor @Test func mainWindowSplitAndSidebarHitTesting() throws {
    _ = NSApplication.shared
    let suite = "SingScope.Test." + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let model = Model(helperStatusProvider: { .ready }, send: { _ in "Preview" }, defaults: prefs)
    model.preview(.running)
    model.logs = "Preview"
    let controller = MainWindowController(model: model, autosaveFrame: false)
    let window = try #require(controller.window)
    defer { window.close() }
    window.setContentSize(NSSize(width: 1040, height: 660))
    let content = try #require(window.contentView)
    content.layoutSubtreeIfNeeded()
    let split = try #require(window.contentViewController as? NSSplitViewController)
    try #require(split.splitViewItems.count == 3)
    let separator = try #require(window.toolbar?.items.compactMap { $0 as? NSTrackingSeparatorToolbarItem }.first)
    #expect(separator.splitView === split.splitView)
    #expect(separator.dividerIndex == 0)
    let table = controller.sidebarViewController.tableView
    #expect(table.numberOfRows == 6)
    for index in [0, 3] {
        #expect(table.delegate?.tableView?(table, isGroupRow: index) == true)
        #expect(table.delegate?.tableView?(table, shouldSelectRow: index) == false)
    }
    model.selectedTab = .settings
    #expect(table.selectedRow == 5)
    for (index, tab) in [(1, MainTab.traffic), (2, .logs), (4, .config), (5, .settings)] {
        content.layoutSubtreeIfNeeded()
        let rect = table.rect(ofRow: index)
        #expect(rect.height > 0 && rect.width > 0)
        let center = NSPoint(x: rect.midX, y: rect.midY)
        #expect(table.row(at: center) == index)
        let point = table.convert(center, to: content)
        #expect(content.safeAreaRect.contains(point))
        // NSView.hitTest takes a point in its superview's coordinate system.
        let hit = try #require(content.hitTest(content.convert(point, to: content.superview)))
        #expect(hit === table || hit.isDescendant(of: table))
        let cell = try #require(table.view(atColumn: 0, row: index, makeIfNecessary: true) as? NSTableCellView)
        #expect(cell.textField?.stringValue == tab.title)
        #expect(cell.convert(cell.bounds, to: content).contains(point))
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        #expect(model.selectedTab == tab)
        #expect(window.title == tab.title)
    }
    model.selectedTab = .traffic
    #expect(table.selectedRow == 1)
    let inspector = split.splitViewItems[2]
    #expect(inspector.isCollapsed)
    controller.uiState.showInspector = true
    content.layoutSubtreeIfNeeded()
    #expect(!inspector.isCollapsed)
}

@MainActor @Test func sidebarPreservesInitialTabAndToolbarContext() throws {
    _ = NSApplication.shared
    let suite = "SingScope.Test." + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    for (preset, tab, index) in [(PreviewPreset.config, MainTab.config, 4), (.settings, .settings, 5)] {
        let model = Model(helperStatusProvider: { .ready }, defaults: prefs)
        model.preview(preset)
        let controller = MainWindowController(model: model, autosaveFrame: false)
        let window = try #require(controller.window)
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(model.selectedTab == tab)
        #expect(window.title == tab.title)
        #expect(controller.sidebarViewController.tableView.selectedRow == index)
        let toolbar = try #require(window.toolbar)
        #expect(!toolbar.items.contains { $0 is NSSearchToolbarItem })
        model.preview(.running)
        let search = try #require(toolbar.items.compactMap { $0 as? NSSearchToolbarItem }.first)
        controller.uiState.totals = true
        #expect(search.searchField.placeholderString == "搜索应用或进程路径")
        controller.uiState.totals = false
        #expect(search.searchField.placeholderString == "搜索应用、域名或规则")
        controller.uiState.query = "Safari"
        #expect(search.searchField.stringValue == "Safari")
        controller.uiState.frozen = model.frame
        #expect(window.subtitle == "列表已暂停")
        #expect(toolbar.items.contains { $0.label == "继续刷新列表" })
        controller.uiState.showInspector = true
        model.selectedTab = .logs
        #expect(window.subtitle.isEmpty)
        #expect(!controller.uiState.showInspector)
        #expect(!toolbar.items.contains { $0 is NSSearchToolbarItem })
        #expect(toolbar.items.contains { $0.label == "复制全部" })
    }
}

@MainActor @Test func contextualToolbarsAreIndependent() throws {
    _ = NSApplication.shared
    let traffic = Model()
    traffic.preview(.running)
    let settings = Model()
    settings.preview(.settings)
    let first = MainWindowController(model: traffic, autosaveFrame: false)
    let second = MainWindowController(model: settings, autosaveFrame: false)
    defer {
        first.window?.close()
        second.window?.close()
    }
    let firstToolbar = try #require(first.window?.toolbar)
    let secondToolbar = try #require(second.window?.toolbar)
    try #require(firstToolbar.identifier != secondToolbar.identifier)
    settings.preview(.running)
    traffic.selectedTab = .logs
    #expect(firstToolbar.items.contains { $0.label == "复制全部" })
    #expect(secondToolbar.items.contains { $0.label == "暂停列表" })
    #expect(!secondToolbar.items.contains { $0.label == "复制全部" })
}

@MainActor @Test func tableSortingAndInspectorSelection() throws {
    let model = Model()
    model.preview(.running)
    let state = TrafficUIState()
    state.observe(model)
    let frame = try #require(model.frame)
    state.rows = frame.rows(.app)
    let selected = state.rows[1].id
    state.selectRow(selected)
    #expect(state.showInspector && state.pinIndex == 1 && state.pinnedRowID == selected)
    state.showInspector = false
    #expect(state.pinnedRowID == nil)
    state.sortOrder = [KeyPathComparator(\Row.name)]
    #expect(state.order.column == .name && !state.order.descending)
    #expect(state.selectedRowID == nil)
    state.sortOrder = [KeyPathComparator(\Row.flows.count, order: .reverse)]
    #expect(state.order.column == .count && state.order.descending)
    state.sortOrder = [KeyPathComparator(\Row.downloaded)]
    #expect(state.order.column == .download && !state.order.descending)
    state.sortOrder = [KeyPathComparator(\Row.uploaded, order: .reverse)]
    #expect(state.order.column == .upload && state.order.descending)
    state.dimension = .recent
    #expect(state.showBytes && state.order.column == .time && state.order.descending)
    state.frozen = frame
    state.query = "example"
    model.phase = .ready
    #expect(!state.showInspector && state.frozen == nil && state.query.isEmpty && state.rows.isEmpty)
}

@MainActor @Test func sidebarReloadsLogsAndDoesNotCopyAnEmptyMessage() async throws {
    _ = NSApplication.shared
    let model = Model(helperStatusProvider: { .ready }, send: { _ in "" })
    model.preview(.running)
    model.logs = "stale"
    let controller = MainWindowController(model: model, autosaveFrame: false)
    let window = try #require(controller.window)
    defer { window.close() }
    controller.sidebarViewController.tableView.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
    for _ in 0..<50 where model.loadingLogs { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.logs == "")
    let copy = try #require(window.toolbar?.items.first { $0.label == "复制全部" })
    #expect(!controller.validateToolbarItem(copy))
}

@MainActor @Test func trafficTableFitsWithInspector() async throws {
    _ = NSApplication.shared
    let model = Model()
    model.preview(.running)
    let controller = MainWindowController(model: model, autosaveFrame: false)
    let window = try #require(controller.window)
    defer { window.close() }
    let content = try #require(window.contentView)
    let detail = controller.splitViewController.splitViewItems[1].viewController.view
    func table(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView, table.headerView != nil { return table }
        for child in view.subviews {
            if let result = table(in: child) { return result }
        }
        return nil
    }

    window.setContentSize(NSSize(width: 860, height: 540))
    window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
    window.orderFront(nil)
    let state = controller.uiState
    for _ in 0..<100 where (table(in: detail)?.numberOfRows ?? 0) == 0 {
        try await Task.sleep(for: .milliseconds(10))
    }
    let initial = try #require(table(in: detail))
    try #require(initial.numberOfRows > 0)
    initial.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
    for _ in 0..<50 where !state.showInspector { try await Task.sleep(for: .milliseconds(10)) }
    #expect(state.showInspector && state.selectedRowID == "Safari")
    for dimension in [Monitor.Dimension.app, .recent] {
        state.dimension = dimension
        for width in [860, 1040, 860] {
            window.setContentSize(NSSize(width: width, height: 540))
            for _ in 0..<50 {
                try await Task.sleep(for: .milliseconds(10))
                content.layoutSubtreeIfNeeded()
                if let table = table(in: detail), table.numberOfRows > 0,
                    table.numberOfColumns == (width == 860 ? 4 : 5) { break }
            }
            #expect(content.frame.width == CGFloat(width))
            #expect(!controller.splitViewController.splitViewItems[2].isCollapsed)
            let list = try #require(table(in: detail))
            let headers = list.tableColumns.map { $0.title }
            #expect(headers.contains("出口") == (width != 860))
            #expect(headers.contains(dimension == .recent ? "关闭时间" : "连接"))
            #expect(headers.contains("下载") && headers.contains("上传"))
            #expect(list.rect(ofColumn: list.numberOfColumns - 1).maxX <= list.visibleRect.maxX + 1)
        }
    }
}
