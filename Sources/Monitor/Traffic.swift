import Foundation

public struct Snapshot: Decodable, Sendable {
    public let downloadTotal, uploadTotal: Int64
    public let connections: [Flow]?
    public let closed: [ClosedFlow]?
    public let appTotals: [String: [Int64]]?
    public let session: String?

    init(
        downloadTotal: Int64, uploadTotal: Int64, connections: [Flow]?, closed: [ClosedFlow]? = nil,
        appTotals: [String: [Int64]]? = nil, session: String? = nil
    ) {
        self.downloadTotal = downloadTotal
        self.uploadTotal = uploadTotal
        self.connections = connections
        self.closed = closed
        self.appTotals = appTotals
        self.session = session
    }

    // sing-box reverses the outbound chain for Clash API. The last tag is
    // the route decision, even if a selector resolves to a different leaf.
    func receivedData(since prior: Snapshot, on outbound: String) -> Bool {
        let old = Dictionary((prior.connections ?? []).map { ($0.id, $0.download) }, uniquingKeysWith: max)
        return (connections ?? []).contains {
            $0.chains?.last == outbound && $0.download > (old[$0.id] ?? 0)
        }
    }
}

public struct Flow: Decodable, Sendable, Identifiable {
    public struct Metadata: Decodable, Sendable {
        public let host, destinationIP, destinationPort, processPath, network: String?
    }
    public let id: String
    public let metadata: Metadata
    public let download, upload: Int64
    public let chains: [String]?
    public let rule: String?

    public var app: String { Self.appName(metadata.processPath ?? "") }
    static func appName(_ raw: String) -> String {
        let path =
            raw.hasSuffix(")")
            ? String(raw.prefix(upTo: raw.range(of: " (", options: .backwards)?.lowerBound ?? raw.endIndex)) : raw
        if let part = path.split(separator: "/").first(where: { $0.hasSuffix(".app") }) {
            return String(part.dropLast(4))
        }
        return path.isEmpty || Int(path) != nil ? "未识别" : (path as NSString).lastPathComponent
    }
    public var appBundlePath: String? { Self.bundlePath(metadata.processPath ?? "") }
    static func bundlePath(_ path: String) -> String? {
        guard let range = path.range(of: ".app/") else {
            return path.hasSuffix(".app") ? path : nil
        }
        return String(path[..<range.upperBound].dropLast())
    }
    public var ip: String { metadata.destinationIP ?? "" }
    public var host: String { metadata.host ?? "" }
    public var target: String { !host.isEmpty ? host : ip.isEmpty ? "未知目标" : ip }
    public var outbound: String { chains?.reversed().joined(separator: " → ") ?? "" }
}

public enum Format {
    public static func bytes(_ value: Double) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var amount = max(0, value)
        var i = 0
        while amount >= 1000 && i < units.count - 1 {
            amount /= 1000
            i += 1
        }
        if i == 0 || amount >= 100 {
            return String(format: "%.0f %@", amount, units[i])
        }
        return String(format: "%.1f %@", amount, units[i])
    }

    public static func rate(_ value: Double) -> String {
        bytes(value) + "/s"
    }

    /// Compact width-stable format for the menu bar (e.g. "0 B/s", "36 KB/s", "1.2 MB/s").
    public static func compactSpeed(_ value: Double) -> String {
        let units = ["B/s", "KB/s", "MB/s", "GB/s", "TB/s"]
        var amount = max(0, value)
        var i = 0
        while amount >= 999.5 && i < units.count - 1 {
            amount /= 1000
            i += 1
        }
        if i <= 1 || amount >= 10 {
            return String(format: "%.0f %@", amount, units[i])
        }
        return String(format: "%.1f %@", amount, units[i])
    }
}

public struct Rate: Sendable, Equatable {
    public var down = 0.0, up = 0.0
    public init() {}
    init(_ down: Int64, _ up: Int64, _ seconds: Double) {
        self.down = Double(max(0, down)) / seconds
        self.up = Double(max(0, up)) / seconds
    }
}

public enum Dimension: String, CaseIterable, Sendable {
    case app = "应用"
    case host = "域名"
    case ip = "IP"
    case connection = "连接"
    case recent = "最近关闭"
}

public struct ClosedFlow: Decodable, Sendable {
    public let flow: Flow
    public let time: Int64
}

public struct Row: Identifiable, Sendable {
    public let id, name: String
    public var rate = Rate()
    public var flows: [Flow] = []
    public var downloaded = 0.0
    public var uploaded = 0.0
    public var bundle: String?
    public var closedAt: Date?
    public var outbound: String {
        let exits = Set(flows.map(\.outbound).filter { !$0.isEmpty })
        return exits.count > 1 ? "\(exits.count) 个出口" : (exits.first ?? "—")
    }
}

public struct RowOrder: Equatable, Sendable {
    public enum Column: Sendable { case automatic, name, count, download, upload, time }
    public var column: Column = .automatic
    public var descending = true
    public init() {}
    public mutating func select(_ value: Column) {
        descending = column == value ? !descending : value != .name
        column = value
    }

    func precedes(_ a: Row, _ b: Row, totals: Bool, recent: Bool) -> Bool {
        if column == .name, a.name != b.name {
            let order = a.name.localizedStandardCompare(b.name)
            if order != .orderedSame { return descending ? order == .orderedDescending : order == .orderedAscending }
        }
        func value(_ row: Row) -> Double {
            let down = totals ? row.downloaded : row.rate.down
            let up = totals ? row.uploaded : row.rate.up
            switch column {
            case .automatic: return recent ? row.closedAt?.timeIntervalSince1970 ?? 0 : down + up
            case .name: return 0
            case .count: return Double(row.flows.count)
            case .download: return down
            case .upload: return up
            case .time: return row.closedAt?.timeIntervalSince1970 ?? 0
            }
        }
        let x = value(a)
        let y = value(b)
        if x != y { return descending ? x > y : x < y }
        let lhs = a.downloaded + a.uploaded
        let rhs = b.downloaded + b.uploaded
        if lhs != rhs { return lhs > rhs }
        return a.name == b.name ? a.id < b.id : a.name < b.name
    }
}

public struct Frame: Sendable {
    public let id = UUID()
    public let snapshot: Snapshot
    public let rate: Rate
    public let hasRate, newSession: Bool
    public let recent: [ClosedFlow]
    let speeds: [String: Rate]

    public func rows(
        _ by: Dimension, query: String = "", totals: Bool = false, order: RowOrder = RowOrder(),
        pin: (id: String, index: Int)? = nil
    ) -> [Row] {
        var groups: [String: Row] = [:]
        let filter = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let cumulative = by == .app && totals
        func include(_ flow: Flow, closed: Date? = nil) {
            if !filter.isEmpty {
                let fields =
                    cumulative
                    ? [flow.app, flow.metadata.processPath ?? ""]
                    : [
                        flow.app, flow.host, flow.ip, flow.outbound, flow.rule ?? "", flow.metadata.processPath ?? "",
                        flow.metadata.destinationPort ?? "", flow.metadata.network ?? "",
                    ]
                guard fields.contains(where: { $0.localizedCaseInsensitiveContains(filter) }) else { return }
            }
            let name: String =
                switch by {
                case .app: flow.app
                case .host: flow.host.isEmpty ? "无域名" : flow.host
                case .ip: flow.ip.isEmpty ? "无 IP" : flow.ip
                case .connection, .recent: flow.target
                }
            let key = (by == .connection || by == .recent) ? flow.id : name
            var row = groups.removeValue(forKey: key) ?? Row(id: key, name: name)
            row.flows.append(flow)
            row.closedAt = closed
            row.bundle = row.bundle ?? flow.appBundlePath
            row.downloaded += Double(flow.download)
            row.uploaded += Double(flow.upload)
            row.rate.down += speeds[flow.id]?.down ?? 0
            row.rate.up += speeds[flow.id]?.up ?? 0
            groups[key] = row
        }
        if by == .recent {
            for record in recent {
                include(record.flow, closed: Date(timeIntervalSince1970: Double(record.time) / 1000))
            }
        } else {
            for flow in snapshot.connections ?? [] {
                if Task.isCancelled { return [] }
                include(flow)
            }
        }
        if cumulative {
            for (path, bytes) in snapshot.appTotals ?? [:] where bytes.count == 2 {
                let name = Flow.appName(path)
                guard
                    filter.isEmpty || name.localizedCaseInsensitiveContains(filter)
                        || path.localizedCaseInsensitiveContains(filter)
                else { continue }
                var row = groups.removeValue(forKey: name) ?? Row(id: name, name: name)
                row.bundle = row.bundle ?? Flow.bundlePath(path)
                row.downloaded += Double(bytes[0])
                row.uploaded += Double(bytes[1])
                groups[name] = row
            }
        }
        var result = groups.values.sorted {
            order.precedes($0, $1, totals: totals || by == .recent, recent: by == .recent)
        }
        if let pin, let index = result.firstIndex(where: { $0.id == pin.id }) {
            let pinned = result.remove(at: index)
            result.insert(pinned, at: min(max(0, pin.index), result.count))
        }
        return result
    }
}

public struct Meter: Sendable {
    private var previous: (Snapshot, Double)?
    private var recent: [ClosedFlow] = []
    public var cursor: String? { recent.first?.flow.id }
    public init() {}

    public mutating func sample(_ next: Snapshot, at time: Double) -> Frame {
        defer { previous = (next, time) }
        let reset =
            previous.map { prior, _ in
                prior.session != next.session || next.downloadTotal < prior.downloadTotal
                    || next.uploadTotal < prior.uploadTotal
            } ?? false
        if reset { recent.removeAll() }
        if let closed = next.closed, !closed.isEmpty {
            var seen = Set<String>()
            var merged: [ClosedFlow] = []
            for item in closed + recent where seen.insert(item.flow.id).inserted {
                merged.append(item)
                if merged.count == 200 { break }
            }
            recent = merged
        }
        guard let (old, last) = previous, time > last, time - last < 4, !reset else {
            return Frame(snapshot: next, rate: Rate(), hasRate: false, newSession: reset, recent: recent, speeds: [:])
        }
        let dt = time - last
        let index = Dictionary((old.connections ?? []).map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
        var speeds: [String: Rate] = [:]
        for flow in next.connections ?? [] {
            let prior = index[flow.id]
            speeds[flow.id] = Rate(flow.download - (prior?.download ?? 0), flow.upload - (prior?.upload ?? 0), dt)
        }
        return Frame(
            snapshot: next,
            rate: Rate(
                next.downloadTotal - old.downloadTotal, next.uploadTotal - old.uploadTotal, dt),
            hasRate: true, newSession: false, recent: recent, speeds: speeds)
    }
}

/// A second can have two samples when switching between the stream and snapshots.
public struct RateHistory: Sendable {
    public struct Point: Identifiable, Sendable {
        public let id: Int
        public let rate: Rate
        public let segment: Int
    }
    public private(set) var points: [Point] = []
    public init() {}
    public mutating func append(_ rate: Rate, at second: Int) {
        if let last = points.last, second < last.id { points.removeAll() }
        points.removeAll { $0.id <= second - 60 || $0.id == second }
        let segment = points.last.map { second - $0.id > 2 ? second : $0.segment } ?? second
        points.append(Point(id: second, rate: rate, segment: segment))
    }
}

public enum Demo {
    public static func snapshot(_ tick: Int, withHistory: Bool = false) -> Snapshot {
        let specs = [
            ("Safari", "video.example", 5_600_000), ("Xcode", "packages.example", 1_800_000),
            ("Safari", "static.example", 610000), ("Terminal", "git.example", 230000),
            ("Mail", "mail.example", 42000), ("Music", "audio.example", 140000),
        ]
        let flows = specs.enumerated().map { i, spec in
            let t = Double(tick)
            let offset = Double(i)
            let bytes = Double(spec.2) * (t + 2.8 * sin(t / 4 + offset) + 0.18 * sin(t * 1.5 + offset))
            let directory = switch spec.0 {
            case "Terminal": "/System/Applications/Utilities"
            case "Music", "Mail": "/System/Applications"
            default: "/Applications"
            }
            let info = Flow.Metadata(
                host: spec.1, destinationIP: "192.0.2.\(i+1)", destinationPort: "443",
                processPath: "\(directory)/\(spec.0).app/Contents/MacOS/\(spec.0)", network: "tcp")
            return Flow(
                id: String(i), metadata: info, download: Int64(bytes), upload: Int64(bytes / Double(5 + i)),
                chains: [i % 3 == 1 ? "direct" : "proxy"], rule: "示例规则")
        }
        let records: [ClosedFlow] =
            withHistory
            ? flows.enumerated().map { i, flow in
                let closed = Flow(
                    id: "closed-\(i)", metadata: flow.metadata, download: Int64(420000 / (i + 1)),
                    upload: Int64(21000 / (i + 1)), chains: ["edge", "proxy"], rule: "domain_suffix=example")
                return ClosedFlow(flow: closed, time: 1_798_796_400_000 - Int64(i * 3500))
            } : []
        var totals: [String: [Int64]] = [:]
        if withHistory {
            totals["/System/Applications/Notes.app/Contents/MacOS/Notes"] = [12_000_000, 73000]
            for record in records {
                let path = record.flow.metadata.processPath ?? ""
                totals[path, default: [0, 0]][0] += record.flow.download
                totals[path, default: [0, 0]][1] += record.flow.upload
            }
        }
        return Snapshot(
            downloadTotal: totals.values.reduce(0) { $0 + $1[0] } + flows.reduce(0) { $0 + $1.download },
            uploadTotal: totals.values.reduce(0) { $0 + $1[1] } + flows.reduce(0) { $0 + $1.upload },
            connections: flows, closed: records, appTotals: withHistory ? totals : nil)
    }
}
