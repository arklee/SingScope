import Foundation
import Monitor
import Testing
import TunnelKit

@testable import SingScope

@Test func primaryAction() {
    #expect(Phase.running.action == "停止 TUN")
    #expect(Phase.recovering.action == "停止 TUN" && !Phase.recovering.busy)
    #expect(Phase.install.action == "安装系统服务…")
    #expect(Phase.missing.action == "导入配置…")
    #expect(Phase.ready.action == "启动 TUN")
    #expect(Phase.invalid.action == "检查配置")
    #expect(Phase.starting.busy && Phase.stopping.busy)
}

@MainActor @Test func refreshWhileLoadingAndOffline() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = ConfigStore(directory: directory, binary: URL(fileURLWithPath: "/bin/false"))
    let missing = Model(store: store, installed: { false })
    await missing.refresh()
    #expect(missing.phase == .missing)
    _ = try await store.editableFile()
    await missing.refresh()
    #expect(missing.phase == .install)
    var calls = 0
    let model = Model(
        store: store, installed: { true },
        send: { _ in
            calls += 1
            try await Task.sleep(for: .milliseconds(40))
            return ""
        })
    let initial = Task { await model.refresh() }
    try await Task.sleep(for: .milliseconds(10))
    await model.refresh()
    await initial.value
    try await Task.sleep(for: .milliseconds(90))
    #expect(model.phase == .ready && calls == 2)
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["SINGSCOPE_WINDOW_PORT"] != nil))
func windowSampling() async throws {
    let port = try #require(UInt16(ProcessInfo.processInfo.environment["SINGSCOPE_WINDOW_PORT"] ?? ""))
    let model = Model(installed: { true }, send: { _ in "OK" })
    model.visible = true
    model.attach(Controller(port: port, secret: "test"))
    defer { model.detach() }
    try await Task.sleep(for: .milliseconds(500))
    #expect(model.frame != nil)
    model.visible = false
    try await Task.sleep(for: .milliseconds(2100))
    #expect(model.rate?.down == 1024)
    #expect(model.frame == nil && model.points.isEmpty)
    model.visible = true
    try await Task.sleep(for: .milliseconds(500))
    #expect(model.frame != nil)
}
