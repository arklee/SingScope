import AppKit
import Monitor
import SwiftUI
import TunnelKit

@main @MainActor final class App: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private let model = Model()
    private var status: NSStatusItem!
    private var window: NSWindow!

    private let stateItem = NSMenuItem()
    private let primaryItem = NSMenuItem()
    private let proxyItem = NSMenuItem()
    private let tunItem = NSMenuItem()
    private let webMenuItem = NSMenuItem()
    private let webSubmenu = NSMenu()
    private let quitItem = NSMenuItem()
    private let stopQuitItem = NSMenuItem()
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
            ("--preview-dark", .running, .darkAqua, "preview-dark"),
            ("--preview-idle", .idle, .aqua, "idle"),
            ("--preview-empty", .empty, .aqua, "empty"),
        ]
        for (flag, preset, appearance, file) in previews where CommandLine.arguments.contains(flag) {
            let model = delegate.model
            model.preview(preset)
            let host = NSHostingView(rootView: Dashboard(model: model))
            host.appearance = NSAppearance(named: appearance)
            host.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date.now.addingTimeInterval(0.35))
            let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(
                to: URL(fileURLWithPath: ".build/" + file + ".png"))
            return
        }

        withExtendedLifetime(delegate) { app.run() }
    }

    private static func exportMenuBarPreview() throws {
        var r = Rate()
        r.up = 2_000
        r.down = 36_000
        let sample = MenuBarRenderer.image(
            running: true, tun: true, systemProxy: true, error: false, rate: r)
        var r2 = Rate()
        r2.up = 128_000
        r2.down = 5_400_000
        let sample2 = MenuBarRenderer.image(
            running: true, tun: false, systemProxy: true, error: false, rate: r2)

        let canvasSize = NSSize(width: 240, height: 64)
        let canvas = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(canvasSize.width * 2), pixelsHigh: Int(canvasSize.height * 2),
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
            tinted.draw(in: NSRect(x: x, y: (canvasSize.height - img.size.height) / 2, width: img.size.width, height: img.size.height))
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

        let monitorItem = menu.addItem(withTitle: "打开主窗口", action: #selector(show), keyEquivalent: "o")
        monitorItem.target = self

        webMenuItem.title = "Web 面板"
        webMenuItem.submenu = webSubmenu
        rebuildWebMenu()
        menu.addItem(webMenuItem)

        for (title, action) in [("重置所有连接", #selector(reset)), ("重启内核", #selector(restart))] {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            liveItems.append(item)
        }

        menu.addItem(.separator())

        let mainMenu = NSMenu()
        let commands = NSMenu()
        let configActions: [(String, Selector, String)] = [
            ("编辑配置 (config.json)", #selector(edit), ","),
            ("检查配置", #selector(check), ""),
            ("导入配置…", #selector(selectFile), ""),
            ("查看内核日志", #selector(logs), ""),
        ]
        for (text, selector, key) in configActions {
            let menuItem = menu.addItem(withTitle: text, action: selector, keyEquivalent: key)
            menuItem.target = self

            let appItem = commands.addItem(withTitle: text, action: selector, keyEquivalent: key)
            appItem.target = self
        }
        commands.addItem(withTitle: "打开主窗口", action: #selector(show), keyEquivalent: "o").target = self
        commands.addItem(withTitle: "搜索连接", action: #selector(search), keyEquivalent: "f").target = self
        commands.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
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

        quitItem.action = #selector(NSApplication.terminate(_:))
        quitItem.target = NSApp
        quitItem.keyEquivalent = "q"
        menu.addItem(quitItem)

        stopQuitItem.title = "停止并退出"
        stopQuitItem.action = #selector(stopAndQuit)
        stopQuitItem.target = self
        stopQuitItem.keyEquivalent = "q"
        stopQuitItem.keyEquivalentModifierMask = [.command, .option]
        stopQuitItem.isAlternate = true
        menu.addItem(stopQuitItem)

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
            if !model.phase.active { show() }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if window != nil { Task { await model.refresh() } }
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshUI()
        Task { await model.refresh() }
    }

    func windowWillClose(_ notification: Notification) { model.visible = false }
    func windowDidMiniaturize(_ notification: Notification) { model.visible = false }
    func windowDidDeminiaturize(_ notification: Notification) { model.visible = true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.phase == .starting || model.phase == .stopping {
            Task {
                while model.phase.busy {
                    try? await Task.sleep(for: .milliseconds(80))
                }
                await model.cleanupBeforeTerminate()
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        if model.phase == .running && (!model.runningWithTUN || model.activeSystemProxyService != nil) {
            Task {
                await model.cleanupBeforeTerminate()
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        return .terminateNow
    }

    // MARK: - Actions

    @objc func togglePrimary() { model.primary() }
    @objc func toggleProxy() { model.setSystemProxy(!model.systemProxyEnabled) }
    @objc func toggleTUN() { model.setTUN(!model.tunEnabled) }
    @objc func reset() { model.connection() }
    @objc func restart() { model.start() }
    @objc func edit() { model.edit() }
    @objc func check() { model.check() }
    @objc func logs() { model.showLogs() }
    @objc func selectFile() { model.selectFile() }
    @objc func stopAndQuit() { model.stop(quit: true) }
    @objc func openCurrentDashboard() { model.openWebDashboard() }
    @objc func selectDashboard(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
            let dash = WebDashboard(rawValue: raw)
        else { return }
        model.openWebDashboard(dash)
    }
    @objc func search() {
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

    // MARK: - Menu & Status Bar Rendering

    private func rebuildWebMenu() {
        webSubmenu.removeAllItems()
        let openItem = webSubmenu.addItem(
            withTitle: "打开 \(model.selectedDashboard.title)", action: #selector(openCurrentDashboard),
            keyEquivalent: "")
        openItem.target = self
        openItem.isEnabled = model.phase == .running
        webSubmenu.addItem(.separator())
        for dash in WebDashboard.allCases {
            let item = webSubmenu.addItem(
                withTitle: dash.title, action: #selector(selectDashboard(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = dash.rawValue
            item.state = dash == model.selectedDashboard ? .on : .off
            item.isEnabled = model.phase == .running || dash != .local
        }
    }

    private func refreshUI() {
        guard let button = status.button else { return }
        let phase = model.phase
        let isRunning = phase == .running

        stateItem.title = isRunning ? "SingScope · \(model.modeBadge)" : "SingScope · \(phase.label)"
        primaryItem.title = isRunning ? "停止 SingScope" : (phase == .missing ? "导入配置…" : phase.primaryTitle)
        primaryItem.isEnabled = !phase.busy

        let portLabel = "127.0.0.1:\(String(model.activeMixedPort))"
        if let service = model.activeSystemProxyService, isRunning {
            proxyItem.title = "系统代理 · \(service) (\(String(model.activeMixedPort)))"
        } else {
            proxyItem.title = "系统代理 (\(portLabel))"
        }
        proxyItem.state = model.systemProxyEnabled ? .on : .off
        proxyItem.isEnabled = !phase.busy

        tunItem.title =
            switch model.helperStatus {
            case .ready: "TUN 模式"
            case .outdated: "TUN 模式（需更新助手）"
            case .notInstalled: "TUN 模式（需安装助手）"
            }
        tunItem.state = model.tunEnabled ? .on : .off
        tunItem.isEnabled = !phase.busy && !model.helperBusy

        for item in liveItems { item.isHidden = !isRunning }
        rebuildWebMenu()

        quitItem.title = (isRunning && model.runningWithTUN) ? "退出界面（TUN 保持运行）" : "退出 SingScope"
        stopQuitItem.isHidden = !isRunning

        let barImage = MenuBarRenderer.image(
            running: isRunning,
            tun: isRunning ? model.runningWithTUN : model.tunEnabled,
            systemProxy: isRunning ? (model.activeSystemProxyService != nil) : model.systemProxyEnabled,
            error: model.error != nil,
            rate: isRunning ? model.rate : nil)
        status.length = NSStatusItem.variableLength
        button.title = ""
        button.image = barImage
        button.imagePosition = .imageOnly
        button.toolTip = stateItem.title
    }
}
