import ServiceManagement
import SwiftUI

struct LoginItemToggle: View {
    @State private var status = SMAppService.mainApp.status
    @State private var updating = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(
                "登录时打开 SingScope",
                isOn: Binding(
                    get: { status == .enabled || status == .requiresApproval },
                    set: update
                )
            ).disabled(updating)
            if status == .requiresApproval {
                Button("在系统设置中允许登录项…") { SMAppService.openSystemSettingsLoginItems() }
                    .buttonStyle(.link)
            }
            if let failure { Text(failure).font(.caption).foregroundStyle(.orange) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = SMAppService.mainApp.status
        }
    }

    private func update(_ enabled: Bool) {
        updating = true
        failure = nil
        Task {
            do {
                if enabled { try SMAppService.mainApp.register() } else { try await SMAppService.mainApp.unregister() }
            } catch { failure = "更改登录项失败，\(error.localizedDescription)" }
            status = SMAppService.mainApp.status
            updating = false
        }
    }
}
