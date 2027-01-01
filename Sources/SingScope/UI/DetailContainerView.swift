import SwiftUI

struct DetailContainerView: View {
    @ObservedObject var model: Model
    let uiState: TrafficUIState

    var body: some View {
        VStack(spacing: 0) {
            StatusBanner(model: model)

            switch model.selectedTab {
            case .traffic:
                TrafficView(model: model, uiState: uiState)
            case .config:
                ConfigView(model: model)
            case .logs:
                LogsView(model: model)
            case .settings:
                SettingsView(model: model)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
    }
}
