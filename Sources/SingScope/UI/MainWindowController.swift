import AppKit
import Combine
import ScreenCaptureKit
import SwiftUI

extension NSToolbarItem.Identifier {
    fileprivate static let search = Self("SingScope.Search")
    fileprivate static let pause = Self("SingScope.Pause")
    fileprivate static let details = Self("SingScope.Details")
    fileprivate static let more = Self("SingScope.More")
    fileprivate static let refresh = Self("SingScope.Refresh")
    fileprivate static let copyLogs = Self("SingScope.CopyLogs")
}

final class MainWindowController: NSWindowController, NSToolbarDelegate, NSSearchFieldDelegate {
    private typealias ID = NSToolbarItem.Identifier
    let model: Model
    let uiState = TrafficUIState()
    let splitViewController = NSSplitViewController()
    let sidebarViewController: SidebarViewController
    private let detailHostingController: NSHostingController<DetailContainerView>
    private let inspectorHostingController: NSHostingController<ConnectionInspectorView>
    private let sidebarItem: NSSplitViewItem
    private let detailItem: NSSplitViewItem
    private let inspectorItem: NSSplitViewItem
    // AppKit mirrors insertions/removals across toolbars with the same ID.
    // Our items follow each window's tab and monitoring state independently.
    private let toolbar = NSToolbar(identifier: "SingScope.MainToolbar.\(UUID().uuidString)")
    private let searchItem = NSSearchToolbarItem(itemIdentifier: .search)
    private var subscriptions = Set<AnyCancellable>()
    private let fixedItems: [ID] = [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace]

    init(model: Model, autosaveFrame: Bool = true) {
        self.model = model
        sidebarViewController = SidebarViewController(model: model)
        detailHostingController = NSHostingController(
            rootView: DetailContainerView(model: model, uiState: uiState))
        inspectorHostingController = NSHostingController(
            rootView: ConnectionInspectorView(model: model, uiState: uiState))
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarViewController)
        detailItem = NSSplitViewItem(viewController: detailHostingController)
        inspectorItem = NSSplitViewItem(inspectorWithViewController: inspectorHostingController)
        let size = NSSize(width: 1040, height: 660)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        super.init(window: window)

        // All three panes must fit the 860 pt minimum, including both dividers.
        sidebarItem.minimumThickness = 180
        sidebarItem.maximumThickness = 248
        sidebarItem.canCollapse = true
        sidebarItem.allowsFullHeightLayout = true
        sidebarItem.titlebarSeparatorStyle = .none
        detailItem.minimumThickness = 408
        detailItem.allowsFullHeightLayout = true
        detailItem.titlebarSeparatorStyle = .none
        inspectorItem.minimumThickness = 258
        inspectorItem.maximumThickness = 360
        inspectorItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        inspectorItem.canCollapse = true
        inspectorItem.allowsFullHeightLayout = true
        inspectorItem.titlebarSeparatorStyle = .none
        inspectorItem.isCollapsed = !uiState.showInspector
        detailHostingController.sizingOptions = []
        inspectorHostingController.sizingOptions = []
        splitViewController.splitView.isVertical = true
        splitViewController.view.frame = NSRect(origin: .zero, size: size)
        splitViewController.splitViewItems = [sidebarItem, detailItem, inspectorItem]
        window.contentViewController = splitViewController
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.displayMode = .iconOnly
        toolbar.delegate = self
        searchItem.searchField.delegate = self
        searchItem.preferredWidthForSearchField = 220
        window.toolbar = toolbar
        window.setContentSize(size)
        window.minSize = NSSize(width: 860, height: 540)
        window.center()
        if autosaveFrame { window.setFrameAutosaveName("SingScope.Main") }
        uiState.observe(model)
        bindWindow()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func bindWindow() {
        model.$selectedTab.combineLatest(model.$phase).sink { [weak self] tab, phase in
            guard let self else { return }
            window?.title = tab.title
            if tab != .traffic { uiState.showInspector = false }
            let items = contextItems(tab, phase)
            if toolbar.items.dropFirst(fixedItems.count).map(\.itemIdentifier) != items {
                while toolbar.items.count > fixedItems.count {
                    toolbar.removeItem(at: toolbar.items.count - 1)
                }
                for id in items { toolbar.insertItem(withItemIdentifier: id, at: toolbar.items.count) }
            }
            toolbar.validateVisibleItems()
        }.store(in: &subscriptions)

        model.$selectedTab.combineLatest(model.$statusUnknown, uiState.$frozen)
            .sink { [weak self] tab, unknown, frozen in
                self?.window?.subtitle =
                    unknown
                    ? "助手状态待确认"
                    : tab == .traffic && frozen != nil ? "列表已暂停" : ""
            }.store(in: &subscriptions)
        uiState.$dimension.combineLatest(uiState.$totals)
            .sink { [weak self] dimension, totals in
                self?.searchItem.searchField.placeholderString =
                    dimension == .app && totals
                    ? "搜索应用或进程路径" : "搜索应用、域名或规则"
            }.store(in: &subscriptions)
        uiState.$query.sink { [weak self] text in
            guard let field = self?.searchItem.searchField, field.stringValue != text else { return }
            field.stringValue = text
        }.store(in: &subscriptions)
        uiState.$showInspector.removeDuplicates().sink { [weak self] show in
            guard let self else { return }
            inspectorItem.isCollapsed = !show
            if let item = toolbar.items.first(where: { $0.itemIdentifier == .details }) {
                configureDetails(item, shown: show)
            }
        }.store(in: &subscriptions)
        // A divider drag can also collapse the inspector. Read back after the
        // current Published setter finishes to avoid re-entering it from KVO.
        inspectorItem.publisher(for: \.isCollapsed, options: [.new])
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, uiState.showInspector == inspectorItem.isCollapsed else { return }
                uiState.showInspector = !inspectorItem.isCollapsed
            }.store(in: &subscriptions)
        uiState.$frozen.sink { [weak self] frame in
            guard let self else { return }
            if let item = toolbar.items.first(where: { $0.itemIdentifier == .pause }) {
                configurePause(item, paused: frame != nil)
            }
        }.store(in: &subscriptions)
        model.$loadingLogs.combineLatest(model.$logs, model.$frame.map { $0 != nil }.removeDuplicates())
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.toolbar.validateVisibleItems() }
            .store(in: &subscriptions)
    }

    private func configurePause(_ item: NSToolbarItem, paused: Bool) {
        item.label = paused ? "继续刷新列表" : "暂停列表"
        item.toolTip = paused ? item.label : "暂停列表，速率图继续更新"
        item.image = NSImage(
            systemSymbolName: paused ? "play.fill" : "pause.fill", accessibilityDescription: item.label)
    }

    private func configureDetails(_ item: NSToolbarItem, shown: Bool) {
        item.label = shown ? "隐藏连接详情" : "显示连接详情"
        item.toolTip = item.label
        item.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: item.label)
    }

    private func contextItems(_ tab: MainTab, _ phase: CorePhase) -> [ID] {
        if tab == .logs { return [.refresh, .copyLogs] }
        return tab == .traffic && phase == .running ? [.pause, .more, .search, .details] : []
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        fixedItems + contextItems(model.selectedTab, model.phase)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        fixedItems + [.search, .pause, .details, .more, .refresh, .copyLogs]
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        func button(_ symbol: String, _ title: String, _ action: Selector) -> NSToolbarItem {
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = title
            item.toolTip = title
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            item.target = self
            item.action = action
            return item
        }
        switch id {
        case .sidebarTrackingSeparator:
            return NSTrackingSeparatorToolbarItem(
                identifier: id, splitView: splitViewController.splitView, dividerIndex: 0)
        case .search: return searchItem
        case .pause:
            let item = button("pause.fill", "暂停列表", #selector(pause))
            configurePause(item, paused: uiState.frozen != nil)
            return item
        case .details:
            let item = button("sidebar.right", "显示连接详情", #selector(details))
            configureDetails(item, shown: uiState.showInspector)
            return item
        case .refresh: return button("arrow.clockwise", "刷新内核日志", #selector(refresh))
        case .copyLogs: return button("doc.on.doc", "复制全部", #selector(copyLogs))
        case .more:
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.label = "更多操作"
            item.toolTip = item.label
            item.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: item.label)
            item.showsIndicator = false
            let menu = NSMenu()
            func add(_ title: String, _ action: Selector) {
                menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
            }
            add("打开 Web 面板", #selector(openWeb))
            add("查看内核日志", #selector(refresh))
            menu.addItem(.separator())
            add("重启内核", #selector(restart))
            add("重置所有连接", #selector(resetConnections))
            item.menu = menu
            return item
        default: return nil
        }
    }

    func focusSearch() {
        if model.selectedTab != .traffic { model.selectedTab = .traffic }
        guard model.phase == .running else { return }
        window?.contentView?.superview?.layoutSubtreeIfNeeded()
        searchItem.beginSearchInteraction()
    }

    func controlTextDidChange(_ obj: Notification) {
        uiState.query = searchItem.searchField.stringValue
    }

    @objc private func pause() { uiState.frozen = uiState.frozen == nil ? model.frame : nil }
    @objc private func details() { uiState.showInspector.toggle() }
    @objc private func refresh() { model.showLogs() }
    @objc private func copyLogs() { if let logs = model.logs { copyToClipboard(logs) } }
    @objc private func restart() { model.start() }
    @objc private func resetConnections() { model.connection() }
    @objc private func openWeb() { model.openLocalDashboard() }

    func renderPreviewImage(appearance: NSAppearance.Name, size: NSSize) -> Data? {
        guard let window, let root = window.contentView?.superview else { return nil }
        window.appearance = NSAppearance(named: appearance)
        window.setContentSize(size)
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        root.layoutSubtreeIfNeeded()
        // SwiftUI starts the row aggregation task when the traffic view appears.
        // Allow a display pass after the result arrives, even on a cold launch.
        let deadline = Date.now.addingTimeInterval(2)
        repeat {
            RunLoop.main.run(until: Date.now.addingTimeInterval(0.05))
        } while model.frame != nil && uiState.rows.isEmpty && Date.now < deadline
        RunLoop.main.run(until: Date.now.addingTimeInterval(0.2))
        root.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        if #available(macOS 14.4, *), let png = previewWindow(window) { return png }
        guard let bitmap = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { return nil }
        root.cacheDisplay(in: root.bounds, to: bitmap)
        return bitmap.representation(using: .png, properties: [:])
    }

    // cacheDisplay misses composited sidebar materials. Only capture our own
    // offscreen preview window, without requesting access to the user's screen.
    @available(macOS 14.4, *)
    private func previewWindow(_ window: NSWindow) -> Data? {
        var done = false
        var png: Data?
        let task = Task {
            defer { done = true }
            let content = try await SCShareableContent.currentProcess
            guard let target = content.windows.first(where: { $0.windowID == window.windowNumber }) else { return }
            let config = SCStreamConfiguration()
            config.width = Int(window.frame.width * window.backingScaleFactor)
            config.height = Int(window.frame.height * window.backingScaleFactor)
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: target), configuration: config)
            png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        }
        let deadline = Date.now.addingTimeInterval(2)
        while !done && Date.now < deadline { RunLoop.main.run(until: Date.now.addingTimeInterval(0.02)) }
        task.cancel()
        return png
    }
}

extension MainWindowController: NSMenuItemValidation, NSToolbarItemValidation {
    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        switch item.itemIdentifier {
        case .refresh: return !model.loadingLogs
        case .copyLogs: return model.logs?.isEmpty == false
        case .pause: return uiState.frozen != nil || model.frame != nil
        default: return true
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(restart) || menuItem.action == #selector(resetConnections) {
            return !model.busy && !model.statusUnknown
        }
        return true
    }
}
