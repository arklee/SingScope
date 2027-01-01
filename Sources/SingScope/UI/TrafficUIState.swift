import Combine
import Foundation
import Monitor

@MainActor final class TrafficUIState: ObservableObject {
    @Published var dimension: Monitor.Dimension = .app {
        didSet {
            guard dimension != oldValue else { return }
            selectedRowID = nil
            rows = []
            sortOrder = dimension == .recent ? [KeyPathComparator(\Row.closedAt, order: .reverse)] : []
        }
    }
    @Published var query = "" {
        didSet { if query != oldValue { selectedRowID = nil } }
    }
    @Published var totals = false {
        didSet { if totals != oldValue { selectedRowID = nil } }
    }
    @Published var frozen: Frame?
    @Published var selectedRowID: String?
    @Published var sortOrder: [KeyPathComparator<Row>] = [] {
        didSet { if sortOrder != oldValue { selectedRowID = nil } }
    }
    @Published var pinIndex = 0
    @Published var rows: [Row] = []
    @Published var showInspector = false

    var showBytes: Bool { totals || dimension == .recent }
    var selectedRow: Row? { rows.first { $0.id == selectedRowID } }
    var pinnedRowID: String? { showInspector ? selectedRowID : nil }

    // The table supplies the column and direction. Frame.rows does the actual
    // sort off the main thread, including rates vs totals and stable tie breaks.
    var order: RowOrder {
        var result = RowOrder()
        guard let sort = sortOrder.first else { return result }
        switch sort.keyPath {
        case \Row.name: result.column = .name
        case \Row.flows.count: result.column = .count
        case \Row.closedAt: result.column = .time
        case \Row.downloaded: result.column = .download
        case \Row.uploaded: result.column = .upload
        default: return result
        }
        result.descending = sort.order == .reverse
        return result
    }

    func selectRow(_ id: String?) {
        guard let id, let index = rows.firstIndex(where: { $0.id == id }) else {
            selectedRowID = nil
            return
        }
        pinIndex = index
        selectedRowID = id
        showInspector = true
    }

    private var subscriptions = Set<AnyCancellable>()

    func observe(_ model: Model) {
        subscriptions.removeAll()
        model.$phase.removeDuplicates().dropFirst().sink { [weak self] phase in
            self?.frozen = nil
            self?.selectedRowID = nil
            self?.query = ""
            self?.rows = []
            if phase != .running { self?.showInspector = false }
        }.store(in: &subscriptions)
        model.$visible.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.frozen = nil
        }.store(in: &subscriptions)
        model.$frame.map { $0?.snapshot.session }.removeDuplicates().dropFirst().compactMap { $0 }
            .sink { [weak self] _ in
                self?.frozen = nil
                self?.selectedRowID = nil
                self?.rows = []
            }.store(in: &subscriptions)
    }

    func applyPreviewFlags(_ args: [String]) {
        totals = args.contains("--preview-totals")
        if args.contains("--preview-recent") {
            dimension = .recent
            selectedRowID = "closed-0"
            showInspector = true
        } else if args.contains("--preview-detail") {
            selectedRowID = "Safari"
            showInspector = true
        }
    }
}
