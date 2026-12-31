import TunnelKit
import AppKit
import SwiftUI
import Monitor

@main @MainActor final class App: NSObject, NSApplicationDelegate {
    private let model = Model()
    private var status: NSStatusItem!
    private var window: NSWindow!
    private let stopItem = NSMenuItem(title: "停止本机内核", action: #selector(stop), keyEquivalent: "")

    static func main() throws {
        signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        let delegate = App()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        if CommandLine.arguments.contains("--preview-tun") {
            delegate.model.blockers = try TunnelGuard.inspect()
            let host = NSHostingView(rootView: TunnelPanel(model: delegate.model).padding(20)
                .frame(width: 510).background(Color(nsColor: .windowBackgroundColor)))
            host.appearance = NSAppearance(named: .aqua)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let bitmap = host.bitmapImageRepForCachingDisplay(in:host.bounds)!
            host.cacheDisplay(in:host.bounds,to:bitmap)
            try bitmap.representation(using:.png,properties:[:])!.write(to: URL(fileURLWithPath: ".build/tun.png"))
            return
        }
        if CommandLine.arguments.contains("--preview") {
            delegate.model.start()
            let host = NSHostingView(rootView: Dashboard(model: delegate.model))
            host.appearance = NSAppearance(named: .aqua)
            host.frame = NSRect(x: 0, y: 0, width: 870, height: 640)
            host.layoutSubtreeIfNeeded()
            let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "docs/preview.png"))
            return
        }
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.addItem(withTitle: "打开 SingScope", action: #selector(show), keyEquivalent: "").target = self
        menu.addItem(withTitle: "内核管理…", action: #selector(manage), keyEquivalent: "").target = self
        stopItem.target = self
        stopItem.isHidden = true
        menu.addItem(stopItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 SingScope", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        status.menu = menu
        let edit = NSMenu()
        for (name, key, action) in [("全选","a","selectAll:"),("复制","c","copy:"),("粘贴","v","paste:"),("剪切","x","cut:")] {
            edit.addItem(withTitle: name, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        let mainMenu = NSMenu()
        mainMenu.addItem(withTitle: "编辑", action: nil, keyEquivalent: "").submenu = edit
        NSApp.mainMenu = mainMenu
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 870, height: 640),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "SingScope"
        window.contentView = NSHostingView(rootView: Dashboard(model: model))
        window.center()
        model.changed = { [weak self] in self?.refresh() }
        model.perform(.restore)
        show()
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.working else { return .terminateNow }
        Task {
            while model.working { try? await Task.sleep(for: .milliseconds(100)) }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
    @objc func stop() { if model.tunnel { model.operate(.disconnect) } else { model.perform(.stop) } }
    @objc func manage() { show(); model.panel = true }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }
    @objc func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
    private func refresh() {
        guard let button = status.button else { return }
        stopItem.title = model.tunnel ? "停止 TUN" : "停止本机内核"
        stopItem.isHidden = !model.tunnel && model.managed == nil && !model.needsCleanup
        button.toolTip = "SingScope · " + model.label
        let text: String
        if let frame = model.frame {
            let prefix = model.source == nil ? "演示 " : ""
            text = prefix + "↓ " + bytes(frame.rate.down) + "/s\n" + prefix + "↑ " + bytes(frame.rate.up) + "/s"
        }
        else { text = model.failed ? "◈ 离线" : "◈ 连接中" }
        button.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)
        ])
    }
}
