import AppKit
import Monitor
import SwiftUI
import TunnelKit

@main @MainActor final class App: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private let model = Model()
    private var status: NSStatusItem!
    private var window: NSWindow!

    private var launching = true
    private let restoreItem = NSMenuItem()
    private let repairItem = NSMenuItem()
    private let stateItem = NSMenuItem()
    private let primaryItem = NSMenuItem()
    private let proxyItem = NSMenuItem()
    private let tunItem = NSMenuItem()
    private let webItem = NSMenuItem()
    private let quitItem = NSMenuItem()
    private var liveItems: [NSMenuItem] = []

    static func main() throws {
        signal(SIGPIPE, SIG_IGN)
        if CommandLine.arguments.contains("--check-tun") {
            do {
                let input = FileHandle.standardInput.readData(ofLength: TunnelProfile.limit + 1)
                let prepared = try TunnelProfile.prepare(
                    input, options: .init(tunEnabled: true, secret: UUID().uuidString))
                let binary = Bundle.main.bundleURL.appending(path: "Contents/Helpers/sing-box")
                try CoreCheck.validate(prepared.config, binary: binary)
                print("配置检查通过 · 本机代理 \(prepared.mixedPort)")
            } catch {
                print(error.localizedDescription)
                exit(1)
            }
            return
        }

        let app = NSApplication.shared
        let delegate = App()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)

        if CommandLine.arguments.contains("--preview-menubar") {
            try exportMenuBarPreview()
            return
        }

        let previews: [(String, PreviewPreset, NSAppearance.Name, String)] = [
            ("--preview", .running, .aqua, "preview"),
            ("--preview-detail", .running, .aqua, "detail"),
            ("--preview-recent", .running, .aqua, "recent"),
            ("--preview-totals", .running, .aqua, "totals"),
            ("--preview-dark", .running, .darkAqua, "preview-dark"),
            ("--preview-idle", .idle, .aqua, "idle"),
            ("--preview-settings", .settings, .aqua, "settings"),
            ("--preview-empty", .empty, .aqua, "empty"),
        ]
        for (flag, preset, appearance, file) in previews where CommandLine.arguments.contains(flag) {
            let model = delegate.model
            model.preview(preset)
            let host = NSHostingView(rootView: Dashboard(model: model))
            host.appearance = NSAppearance(named: appearance)
            let compact = CommandLine.arguments.contains("--compact")
            host.frame = NSRect(x: 0, y: 0, width: compact ? 780 : 900, height: compact ? 500 : 600)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date.now.addingTimeInterval(0.35))
            let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(
                to: URL(fileURLWithPath: ".build/" + file + ".png"))
            return
        }

        // Two app builds share the same on-disk recovery records and helper.
        if let id = Bundle.main.bundleIdentifier,
            let existing = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .first(where: { $0.processIdentifier != getpid() && !$0.isTerminated })
        {
            existing.activate()
            return
        }
        withExtendedLifetime(delegate) { app.run() }
    }

    private static func exportMenuBarPreview() throws {
        var r = Rate()
        r.up = 2_000
        r.down = 36_000
        let sample = MenuBarRenderer.image(
            running: true, error: false, rate: r)
        var r2 = Rate()
        r2.up = 128_000
        r2.down = 5_400_000
        let sample2 = MenuBarRenderer.image(
            style: .speeds, running: true, error: false, rate: r2)

        let canvasSize = NSSize(width: 240, height: 64)
        let canvas = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(canvasSize.width * 2),
            pixelsHigh: Int(canvasSize.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        canvas.size = canvasSize
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
        NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.13, alpha: 1).setFill()
        NSRect(origin: .zero, size: canvasSize).fill()

        for (img, x) in [(sample, CGFloat(28)), (sample2, CGFloat(130))] {
            let tinted = NSImage(size: img.size, flipped: false) { rect in
                img.draw(in: rect)
                NSColor.white.set()
                rect.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(
                in: NSRect(
                    x: x, y: (canvasSize.height - img.size.height) / 2,
                    width: img.size.width, height: img.size.height))
        }
        NSGraphicsContext.restoreGraphicsState()
        try canvas.representation(using: .png, properties: [:])!.write(
            to: URL(fileURLWithPath: ".build/menubar.png"))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false

        stateItem.isEnabled = false
        menu.addItem(stateItem)

        primaryItem.target = self
        primaryItem.action = #selector(togglePrimary)
        menu.addItem(primaryItem)

        menu.addItem(.separator())

        proxyItem.target = self
        proxyItem.action = #selector(toggleProxy)
        menu.addItem(proxyItem)

        tunItem.target = self
        tunItem.action = #selector(toggleTUN)
        menu.addItem(tunItem)

        menu.addItem(.separator())

        let mainMenu = NSMenu()
        let commands = NSMenu()
        for parent in [menu, commands] {
            parent.addItem(withTitle: "流量监控", action: #selector(openTraffic), keyEquivalent: "o").target = self
        }
        webItem.target = self
        webItem.action = #selector(openLocalDashboard)
        menu.addItem(webItem)
        menu.addItem(.separator())

        func submenu(_ title: String) -> NSMenu {
            let child = NSMenu()
            child.autoenablesItems = false
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = child
            return child
        }

        let config = submenu("配置文件")
        for (title, action) in [
            ("编辑 config.json", #selector(edit)), ("检查配置", #selector(check)), ("导入配置…", #selector(selectFile)),
        ] {
            config.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        restoreItem.title = "恢复上一版…"
        restoreItem.target = self
        restoreItem.action = #selector(restore)
        config.addItem(restoreItem)

        let diagnostics = submenu("网络诊断")
        for (title, action) in [("重置所有连接", #selector(reset)), ("重启内核", #selector(restart))] {
            let item = diagnostics.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            liveItems.append(item)
        }
        diagnostics.addItem(withTitle: "查看内核日志…", action: #selector(logs), keyEquivalent: "").target = self
        repairItem.title = "修复网络设置"
        repairItem.target = self
        repairItem.action = #selector(repair)
        diagnostics.addItem(repairItem)
        for parent in [menu, commands] {
            parent.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: ",").target = self
        }
        commands.addItem(withTitle: "搜索连接", action: #selector(search), keyEquivalent: "f").target = self
        commands.addItem(.separator())
        commands.addItem(
            withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        commands.addItem(
            withTitle: "退出 SingScope", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        mainMenu.addItem(withTitle: "SingScope", action: nil, keyEquivalent: "").submenu = commands

        let editMenu = NSMenu()
        for (name, key, action) in [
            ("全选", "a", "selectAll:"), ("复制", "c", "copy:"), ("粘贴", "v", "paste:"), ("剪切", "x", "cut:"),
        ] {
            editMenu.addItem(withTitle: name, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        mainMenu.addItem(withTitle: "编辑", action: nil, keyEquivalent: "").submenu = editMenu
        NSApp.mainMenu = mainMenu

        menu.addItem(.separator())

        quitItem.title = "退出 SingScope"
        quitItem.action = #selector(NSApplication.terminate(_:))
        quitItem.target = NSApp
        quitItem.keyEquivalent = "q"
        menu.addItem(quitItem)

        status.menu = menu

        let controller = NSHostingController(rootView: Dashboard(model: model))
        window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = "SingScope"
        window.setContentSize(NSSize(width: 900, height: 600))
        window.minSize = NSSize(width: 780, height: 500)
        window.center()
        window.setFrameAutosaveName("SingScope.Main")

        model.changed = { [weak self] in self?.refreshUI() }
        model.reveal = { [weak self] in self?.show() }
        refreshUI()

        Task {
            await model.refresh()
            launching = false
            if model.shouldShowOnLaunch { show() }
            if model.shouldAutoConnect {
                model.start()
            } else if model.autoConnect && model.phase == .ready && model.tunEnabled && !model.helperReady {
                model.message = "自动连接需要可用的 TUN 后台助手，请在设置中安装或更新。"
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if !launching, window != nil { Task { await model.refresh() } }
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshUI()
        if !launching { Task { await model.refresh() } }
    }

    func windowWillClose(_ notification: Notification) { model.visible = false }
    func windowDidMiniaturize(_ notification: Notification) { model.visible = false }
    func windowDidDeminiaturize(_ notification: Notification) { model.visible = true }

    // Quit stops everything: system proxy, local core, and TUN daemon (restoring DNS).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            while model.busy {
                try? await Task.sleep(for: .milliseconds(80))
            }
            let restored = await model.cleanupBeforeTerminate()
            sender.reply(toApplicationShouldTerminate: restored)
        }
        return .terminateLater
    }

    // MARK: - Actions

    @objc func openTraffic() {
        model.selectedTab = .traffic
        show()
    }
    @objc func restore() { model.replace(with: nil) }
    @objc func repair() {
        show()
        model.repairNetwork()
    }
    @objc func togglePrimary() { model.primary() }
    @objc func toggleProxy() { model.setSystemProxy(!model.proxyChecked) }
    @objc func toggleTUN() { model.setTUN(!model.tunChecked) }
    @objc func reset() { model.connection() }
    @objc func restart() { model.start() }
    @objc func edit() { model.edit() }
    @objc func check() { model.check() }
    @objc func logs() { model.showLogs() }
    @objc func selectFile() { model.selectFile() }
    @objc func openLocalDashboard() { model.openLocalDashboard() }
    @objc func openSettings() {
        model.selectedTab = .settings
        show()
    }
    @objc func search() {
        model.selectedTab = .traffic
        show()
        model.searchRequest += 1
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }
    @objc func show() {
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        model.visible = true
    }

    // MARK: - Status Bar Rendering

    private func refreshUI() {
        guard let button = status.button else { return }
        let phase = model.phase
        let isRunning = phase == .running

        stateItem.title =
            model.statusUnknown
            ? "SingScope · 助手状态待确认"
            : isRunning ? "SingScope · \(model.modeBadge)" : "SingScope · \(phase.label)"
        primaryItem.title =
            phase == .ready ? model.startTitle : phase.primaryTitle
        primaryItem.isEnabled = !model.busy && (!model.statusUnknown || isRunning)

        proxyItem.title = model.activeSystemProxyService.map { "系统代理 · \($0)" } ?? "系统代理"
        restoreItem.isEnabled = model.canRestore && !model.busy
        repairItem.isEnabled = !isRunning && !model.busy && !model.statusUnknown
        proxyItem.state = model.proxyChecked ? .on : .off
        proxyItem.isEnabled = !model.busy && !model.statusUnknown

        tunItem.title =
            switch model.helperStatus {
            case .ready: "TUN 模式"
            case .outdated: "TUN 模式（需更新助手）"
            case .notInstalled: "TUN 模式（需安装助手）"
            }
        tunItem.state = model.tunChecked ? .on : .off
        tunItem.isEnabled = !model.busy && !model.statusUnknown

        webItem.title = model.activeDashboard.map { "Web 面板 · \($0.title)" } ?? "Web 面板…"

        for item in liveItems {
            item.isHidden = !isRunning
            item.isEnabled = !model.busy && !model.statusUnknown
        }

        button.image = MenuBarRenderer.image(
            style: model.barStyle, running: isRunning,
            error: model.error != nil || model.statusUnknown, rate: model.rate)
        button.imagePosition = .imageOnly
        let speed = (isRunning ? model.rate : nil).map { "下载 \(Format.rate($0.down)) · 上传 \(Format.rate($0.up))" } ?? ""
        let endpoint = isRunning ? "127.0.0.1:\(model.activeMixedPort)" : ""
        let description = [stateItem.title, speed, endpoint, model.networkStatus, model.error ?? ""]
            .filter { !$0.isEmpty }.joined(separator: "\n")
        button.toolTip = description
        button.setAccessibilityLabel(description)
    }
}
