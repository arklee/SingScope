import CoreService
import Monitor
import SwiftUI

func bytes(_ value: Double) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"]
    var amount = value
    var i = 0
    while amount >= 1000 && i < units.count - 1 {
        amount /= 1000
        i += 1
    }
    return String(format: amount >= 100 || i == 0 ? "%.0f " : "%.2f ", amount) + units[i]
}

@MainActor final class Model: ObservableObject {
    @Published var demoMode = false
    @Published var showTunnel = false
    @Published var frame: Frame?
    @Published var points: [Rate] = []
    @Published var source: Controller?
    @Published var failed = false
    @Published var managed: LocalProfile?
    @Published var working = false
    @Published var needsCleanup = false
    @Published var message: String?
    @Published var tunnel = false
    @Published var recoveryReport = ""
    @Published var installed = false
    @Published var blockers = ["正在检查网络状态"]
    @Published var panel = false
    var changed: (() -> Void)?
    private var task: Task<Void, Never>?
    private var meter = Meter()
    private var tick = 100
    var trial: Bool { managed?.isTrial == true }
    var label: String {
        if tunnel { return failed ? "TUN · 正在检查连接" : "原生 TUN" }
        if needsCleanup { return "服务异常" }
        if let managed {
            return failed ? "控制器暂不可用" : (managed.isTrial ? "本机试用 · " : "本机代理 · ") + portsText(managed)
        }
        return source.map { "本机 · 127.0.0.1:\($0.port)" } ?? (demoMode ? "离线演示" : "未连接")
    }

    func start(_ controller: Controller? = nil, simulate: Bool = false) {
        demoMode = simulate
        task?.cancel()
        source = controller
        meter = Meter()
        failed = false
        frame = nil
        points = []
        if controller == nil {
            guard simulate else {
                changed?()
                return
            }
            for _ in 0...60 { demo() }
        }
        changed?()
        task = Task {
            while !Task.isCancelled {
                if let controller {
                    do {
                        let snapshot = try await controller.read()
                        guard !Task.isCancelled else { return }
                        failed = false
                        accept(snapshot, time: Date().timeIntervalSinceReferenceDate)
                    } catch {
                        guard !Task.isCancelled else { return }
                        failed = true
                        meter = Meter()
                        frame = nil
                        if tunnel && !working { operate(.refresh) }
                    }
                } else {
                    demo()
                }
                changed?()
                try? await Task.sleep(for: .seconds(failed ? 4 : 1))
            }
        }
    }
    private func demo() {
        tick += 1
        accept(Demo.snapshot(tick), time: Double(tick))
    }
    private func accept(_ snapshot: Snapshot, time: Double) {
        let result = meter.sample(snapshot, at: time)
        frame = result
        points.append(result.rate)
        if points.count > 60 { points.removeFirst() }
    }
}
