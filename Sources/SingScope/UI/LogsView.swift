import SwiftUI

struct LogsView: View {
    @ObservedObject var model: Model

    var body: some View {
        if let text = model.logs, !text.isEmpty {
            ScrollView {
                Text(text)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
            .background(Color(nsColor: .textBackgroundColor))
        } else if model.loadingLogs {
            ProgressView("正在读取日志…")
        } else {
            ContentUnavailableView(
                "暂无内核日志", systemImage: "terminal",
                description: Text("内核产生输出后，点击工具栏中的刷新按钮查看。"))
        }
    }
}
