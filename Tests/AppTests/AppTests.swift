import Foundation
import Monitor
import Testing
import TunnelKit

@testable import SingScope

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
    let model = Model(
        store: store,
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

@MainActor @Test func toggleSystemProxyAndDashboardSelection() async throws {
    let suite = "SingScope.Test." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let model = Model(helperStatusProvider: { .ready }, defaults: defaults)
    #expect(model.systemProxyEnabled == true)
    #expect(model.tunEnabled == false)
    model.setSystemProxy(false)
    #expect(model.systemProxyEnabled == false)
    model.setTUN(true)
    #expect(model.tunEnabled == true)
    model.selectedDashboard = .metacubexd
    #expect(defaults.string(forKey: "singscope.webDashboard") == "metacubexd")
}
