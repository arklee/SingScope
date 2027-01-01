import AppKit
import Monitor
import SwiftUI
import TunnelKit

@main @MainActor final class App: NSObject, NSApplicationDelegate {
    private let model = Model()
    private var status: NSStatusItem!
    private var window: NSWindow!
    private let stateItem = NSMenuItem()
    private let quitItem = NSMenuItem(
        title: "退出 SingScope", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    private let stopItem = NSMenuItem(title: "停止本机内核", action: #selector(stop), keyEquivalent: "")

    static func main() throws {
        signal(SIGPIPE, SIG_IGN)
        if CommandLine.arguments.contains("--check-tun") {
            do {
                let input = FileHandle.standardInput.readData(ofLength: TunnelProfile.limit + 1)
                let prepared = try TunnelProfile.prepare(input, secret: UUID().uuidString)
                let binary = Bundle.main.bundleURL.appending(path: "Contents/Helpers/sing-box")
                try CoreCheck.validate(prepared.config, binary: binary)
                try CoreCheck.validate(prepared.localTrial(), binary: binary)
                print("TUN 与本机试用配置检查通过 · " + prepared.summary)
            } catch {
                print("配置检查失败，未启动内核。")
                exit(1)
            }
            return
        }
        let app = NSApplication.shared
        let delegate = App()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        if CommandLine.arguments.contains("--preview-tun") {
            delegate.model.blockers = try TunnelGuard.inspect()
            let example = try Data(contentsOf: URL(fileURLWithPath: "examples/vless-vision.json"))
            let summary = try TunnelProfile.prepare(example, secret: "preview").summary
            let host = NSHostingView(
                rootView: TunnelPanel(model: delegate.model, previewSummary: summary).padding(20)
                    .frame(width: 510).background(Color(nsColor: .windowBackgroundColor)))
            host.appearance = NSAppearance(named: .aqua)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(
                to: URL(fileURLWithPath: ".build/tun.png"))
            return
        }
        let idle = CommandLine.arguments.contains("--preview-idle")
        if CommandLine.arguments.contains("--preview") || idle {
            delegate.model.start(simulate: !idle)
            let host = NSHostingView(rootView: Dashboard(model: delegate.model))
            host.appearance = NSAppearance(named: .aqua)
            host.frame = NSRect(x: 0, y: 0, width: 870, height: 640)
            host.layoutSubtreeIfNeeded()
            let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(
                to: URL(fileURLWithPath: idle ? ".build/idle.png" : "docs/preview.png"))
            return
        }
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.addItem(stateItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "打开 SingScope", action: #selector(show), keyEquivalent: "").target =
            self
        menu.addItem(withTitle: "配置与启动…", action: #selector(manage), keyEquivalent: "").target = self
        stopItem.target = self
        stopItem.isHidden = true
        menu.addItem(stopItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)
        status.menu = menu
        let edit = NSMenu()
        for (name, key, action) in [
            ("全选", "a", "selectAll:"), ("复制", "c", "copy:"), ("粘贴", "v", "paste:"), ("剪切", "x", "cut:"),
        ] {
            edit.addItem(withTitle: name, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        let mainMenu = NSMenu()
        mainMenu.addItem(withTitle: "编辑", action: nil, keyEquivalent: "").submenu = edit
        NSApp.mainMenu = mainMenu
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 870, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = "SingScope"
        window.contentView = NSHostingView(rootView: Dashboard(model: model))
        window.center()
        model.changed = { [weak self] in self?.refresh() }
        refresh()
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
    @objc func manage() {
        show()
        model.showTunnel = !model.needsCleanup && (model.managed == nil || model.trial)
        model.panel = true
    }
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
        stopItem.title = model.tunnel ? "停止 TUN" : model.trial ? "停止本机试用" : "停止本机内核"
        stopItem.isHidden = !model.tunnel && model.managed == nil && !model.needsCleanup
        stateItem.title = "SingScope · " + model.label
        quitItem.title = stopItem.isHidden ? "退出 SingScope" : "退出界面（内核继续运行）"
        button.toolTip = stateItem.title
        if let frame = model.frame, !model.demoMode {
            status.length = 84
            button.image = nil
            let text = "↓ " + bytes(frame.rate.down) + "/s\n↑ " + bytes(frame.rate.up) + "/s"
            let style = NSMutableParagraphStyle()
            style.alignment = .right
            style.maximumLineHeight = 10.5
            button.attributedTitle = NSAttributedString(
                string: text,
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium),
                    .paragraphStyle: style,
                ])
        } else {
            status.length = NSStatusItem.variableLength
            button.imagePosition = .imageLeading
            button.image = NSImage(
                systemSymbolName: model.failed ? "exclamationmark.triangle" : "waveform.path.ecg",
                accessibilityDescription: stateItem.title)
            button.title = model.demoMode ? " 演示" : model.failed ? " 离线" : ""
        }
    }
}
