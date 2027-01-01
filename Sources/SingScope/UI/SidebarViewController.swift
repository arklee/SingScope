import AppKit
import Combine
import SwiftUI

final class SidebarViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private enum Entry {
        case group(String)
        case item(MainTab)

        var tab: MainTab? {
            if case .item(let tab) = self { return tab }
            return nil
        }
    }

    let tableView = NSTableView()
    private let entries: [Entry] = [
        .group("监控"), .item(.traffic), .item(.logs),
        .group("管理"), .item(.config), .item(.settings),
    ]
    private let model: Model
    private var selection: AnyCancellable?
    // Disallowing empty selection can select the first tab during initial reload.
    private var syncing = true

    init(model: Model) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 204, height: 660))
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 8, left: 0, bottom: 0, right: 0)
        scroll.documentView = tableView
        tableView.style = .sourceList
        tableView.backgroundColor = .clear
        tableView.headerView = nil
        tableView.floatsGroupRows = false
        tableView.allowsEmptySelection = false
        tableView.allowsMultipleSelection = false
        tableView.rowHeight = 30
        let column = NSTableColumn(identifier: .init("Navigation"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.delegate = self
        tableView.dataSource = self

        let divider = NSBox()
        divider.boxType = .separator
        let dock = NSHostingView(rootView: SidebarControlDock(model: model))
        dock.sizingOptions = [.intrinsicContentSize]
        dock.setContentHuggingPriority(.required, for: .vertical)
        for child in [scroll, divider, dock] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: divider.topAnchor),
            divider.bottomAnchor.constraint(equalTo: dock.topAnchor),
            dock.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
        ])
        tableView.reloadData()
        syncing = false
        selection = model.$selectedTab.removeDuplicates().sink { [weak self] tab in
            guard let self, let index = entries.firstIndex(where: { $0.tab == tab }),
                tableView.selectedRow != index
            else { return }
            syncing = true
            tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            syncing = false
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        entries[row].tab == nil
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        entries[row].tab != nil
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let index = tableView.selectedRow
        guard !syncing, entries.indices.contains(index), let tab = entries[index].tab,
            tab != model.selectedTab
        else { return }
        if tab == .logs {
            model.showLogs()
        } else {
            model.selectedTab = tab
        }
    }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSTableCellView()
        let label = NSTextField(labelWithString: "")
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        cell.textField = label
        label.centerYAnchor.constraint(equalTo: cell.centerYAnchor).isActive = true
        switch entries[row] {
        case .group(let title):
            label.stringValue = title
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
            label.textColor = .secondaryLabelColor
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4).isActive = true
        case .item(let tab):
            label.stringValue = tab.title
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: nil)
            icon.contentTintColor = .controlAccentColor
            icon.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(icon)
            cell.imageView = icon
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 18),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
            ])
        }
        return cell
    }
}

private struct SidebarControlDock: View {
    @ObservedObject var model: Model

    // When stopped, the traffic page already has the primary action.
    private var showAction: Bool {
        if model.selectedTab == .config && model.phase == .missing { return false }
        return model.selectedTab != .traffic || model.phase.active
    }

    var body: some View {
        VStack(spacing: 14) {
            if showAction || model.busy {
                HStack(spacing: 6) {
                    if model.busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Circle()
                            .fill(
                                model.statusUnknown ? Color.orange : model.phase == .running ? .green : .secondary
                            )
                            .frame(width: 8, height: 8)
                    }
                    Text(model.statusUnknown ? "待确认" : model.phase.label)
                        .font(.callout.weight(.medium))
                    Spacer(minLength: 4)
                    if !model.busy {
                        Button(model.phase.primaryTitle, action: model.primary)
                            .disabled(model.statusUnknown && model.phase != .running)
                    }
                }
            }

            Toggle(isOn: Binding(get: { model.proxyChecked }, set: model.setSystemProxy)) {
                Text("系统代理").frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(model.busy || model.statusUnknown)
            .help(model.activeSystemProxyService ?? "为当前网络服务启用系统代理")
            Toggle(isOn: Binding(get: { model.tunChecked }, set: model.setTUN)) {
                Text("TUN 模式").frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(model.busy || model.statusUnknown)
            .help("通过后台助手接管流量")
        }
        .frame(maxWidth: .infinity)
        .toggleStyle(.switch)
        .controlSize(.regular)
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }
}
