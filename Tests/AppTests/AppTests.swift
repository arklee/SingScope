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
