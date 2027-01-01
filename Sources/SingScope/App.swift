import AppKit
import Monitor
import SwiftUI
import TunnelKit

@main @MainActor final class App: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private let model = Model()
    private var status: NSStatusItem!
    private var window: NSWindow!
    private let stateItem = NSMenuItem()
    private let primary = NSMenuItem()
    private let quitItem = NSMenuItem()
    private let stopQuit = NSMenuItem()
    private var liveItems: [NSMenuItem] = []

    static func main() throws {
        signal(SIGPIPE, SIG_IGN)
        if CommandLine.arguments.contains("--check-tun") {
            do {
                let input = FileHandle.standardInput.readData(ofLength: TunnelProfile.limit + 1)
                let prepared = try TunnelProfile.prepare(input, secret: UUID().uuidString)
                let binary = Bundle.main.bundleURL.appending(path: "Contents/Helpers/sing-box")
                try CoreCheck.validate(prepared.config, binary: binary)
                print("配置检查通过 · " + prepared.summary)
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
        for (flag, state, file) in [
            ("--preview", Phase.running, "preview"), ("--preview-idle", .ready, "idle"),
            ("--preview-install", .install, "install"), ("--preview-empty", .missing, "empty"),
        ] where CommandLine.arguments.contains(flag) {
            let model = delegate.model
            model.preview(state)
            let host = NSHostingView(rootView: Dashboard(model: model))
            host.appearance = NSAppearance(named: .aqua)
            host.frame = NSRect(x: 0, y: 0, width: 890, height: 640)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date.now.addingTimeInterval(0.3))
            let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(
                to: URL(fileURLWithPath: ".build/" + file + ".png"))
            return
        }
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        stateItem.isEnabled = false
        menu.addItem(stateItem)
        primary.target = self
        primary.action = #selector(toggle)
        menu.addItem(primary)
        for (title, action) in [("重置连接", #selector(reset)), ("重启 TUN", #selector(restart))] {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            liveItems.append(item)
        }
        menu.addItem(.separator())
        let actions = [
            ("打开流量监控", #selector(show), "o"), ("编辑配置…", #selector(edit), ","),
            ("检查配置", #selector(check), ""), ("导入配置…", #selector(selectFile), ""),
            ("查看内核日志", #selector(logs), ""),
        ]
        let mainMenu = NSMenu()
        let commands = NSMenu()
        for (text, selector, key) in actions {
            for m in [menu, commands] {
                let item = m.addItem(withTitle: text, action: selector, keyEquivalent: key)
                item.target = self
                if selector == #selector(logs) { item.isHidden = !TunnelID.installed }
            }
        }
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
        stopQuit.title = "停止 TUN 并退出"
        stopQuit.action = #selector(stopAndQuit)
        stopQuit.target = self
        stopQuit.keyEquivalent = "q"
        stopQuit.keyEquivalentModifierMask = [.command, .option]
        stopQuit.isAlternate = true
        menu.addItem(stopQuit)
        status.menu = menu

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 890, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = "SingScope"
        window.contentView = NSHostingView(rootView: Dashboard(model: model))
        window.center()
        window.setFrameAutosaveName("SingScope.Main")
        model.changed = { [weak self] in self?.refresh() }
        model.reveal = { [weak self] in self?.show() }
        refresh()
        Task {
            await model.refresh()
            if !model.phase.active { show() }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if window != nil { Task { await model.refresh() } }
    }
    func menuWillOpen(_ menu: NSMenu) {
        menu.item(withTitle: "查看内核日志")?.isHidden = !TunnelID.installed
        Task { await model.refresh() }
    }
    func windowWillClose(_ notification: Notification) { model.visible = false }
    func windowDidMiniaturize(_ notification: Notification) { model.visible = false }
    func windowDidDeminiaturize(_ notification: Notification) { model.visible = true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.phase == .starting || model.phase == .stopping else { return .terminateNow }
        Task {
            while model.phase.busy { try? await Task.sleep(for: .milliseconds(100)) }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    @objc func toggle() { model.primary() }
    @objc func reset() { model.connection() }
    @objc func restart() { model.start() }
    @objc func edit() { model.edit() }
    @objc func check() { model.check() }
    @objc func logs() { model.showLogs() }
    @objc func selectFile() { model.selectFile() }
    @objc func stopAndQuit() { model.stop(quit: true) }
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

    private func refresh() {
        guard let button = status.button else { return }
        let phase = model.phase
        stateItem.title = "SingScope · " + phase.label
        primary.title = phase.action
        primary.isEnabled = !phase.busy
        for item in liveItems { item.isHidden = !phase.active }
        quitItem.title = phase.active ? "退出界面（TUN 保持运行）" : "退出 SingScope"
        stopQuit.isHidden = !phase.active
        button.toolTip = stateItem.title
        if let rate = model.rate, phase.active {
            status.length = 82
            button.image = nil
            button.imagePosition = .imageLeading
            button.cell?.usesSingleLineMode = false
            let style = NSMutableParagraphStyle()
            style.alignment = .right
            style.maximumLineHeight = 10.5
            let text = "↓ " + speed(rate.down) + "\n↑ " + speed(rate.up)
            button.attributedTitle = NSAttributedString(
                string: text,
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium),
                    .paragraphStyle: style,
                ])
        } else {
            status.length = NSStatusItem.variableLength
            button.title = ""
            button.imagePosition = .imageOnly
            button.image = NSImage(
                systemSymbolName: phase == .recovering || model.error != nil
                    ? "exclamationmark.triangle" : "waveform.path.ecg",
                accessibilityDescription: stateItem.title)
        }
    }

    private func speed(_ value: Double) -> String {
        var n = value
        var units = ["B", "KB", "MB", "GB", "TB"]
        while n >= 999.5 && units.count > 1 {
            n /= 1000
            units.removeFirst()
        }
        return String(format: n >= 100 || units.count == 5 ? "%.0f " : "%.1f ", n) + units[0] + "/s"
    }
}
