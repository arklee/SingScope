import Foundation

public struct Snapshot: Decodable, Sendable {
    public let downloadTotal, uploadTotal: Int64
    public let connections: [Flow]?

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

    public var app: String {
        let path = metadata.processPath ?? ""
        if let part = path.split(separator: "/").first(where: { $0.hasSuffix(".app") }) {
            return String(part.dropLast(4))
        }
        return path.isEmpty ? "未识别" : (path as NSString).lastPathComponent
    }
    public var appBundlePath: String? {
        guard let path = metadata.processPath, !path.isEmpty else { return nil }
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
}

public struct Row: Identifiable, Sendable {
    public let id, name: String
    public var rate = Rate()
    public var flows: [Flow] = []
    public var downloaded = 0.0
    public var uploaded = 0.0
}

public struct Frame: Sendable {
    public let id = UUID()
    public let snapshot: Snapshot
    public let rate: Rate
    let speeds: [String: Rate]
    public func rows(_ by: Dimension, query: String = "", totals: Bool = false) -> [Row] {
        var groups: [String: Row] = [:]
        for flow in snapshot.connections ?? [] {
            if !query.isEmpty
                && ![flow.app, flow.host, flow.ip, flow.outbound, flow.metadata.processPath ?? ""]
                    .contains(where: { $0.localizedCaseInsensitiveContains(query) })
            {
                continue
            }
            let name =
                switch by {
                case .app: flow.app
                case .host: flow.host.isEmpty ? "无域名" : flow.host
                case .ip: flow.ip.isEmpty ? "无 IP" : flow.ip
                case .connection: flow.target
                }
            let key = by == .connection ? flow.id : name
            var row = groups.removeValue(forKey: key) ?? Row(id: key, name: name)
            row.flows.append(flow)
            row.downloaded += Double(flow.download)
            row.uploaded += Double(flow.upload)
            row.rate.down += speeds[flow.id]?.down ?? 0
            row.rate.up += speeds[flow.id]?.up ?? 0
            groups[key] = row
        }
        return groups.values.sorted {
            let a = totals ? $0.downloaded + $0.uploaded : $0.rate.down + $0.rate.up
            let b = totals ? $1.downloaded + $1.uploaded : $1.rate.down + $1.rate.up
            if a != b { return a > b }
            let lhs = $0.downloaded + $0.uploaded
            let rhs = $1.downloaded + $1.uploaded
            if lhs != rhs { return lhs > rhs }
            return $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name
        }
    }
}

public struct Meter: Sendable {
    private var previous: (Snapshot, Double)?
    public init() {}
    public mutating func sample(_ next: Snapshot, at time: Double) -> Frame {
        defer { previous = (next, time) }
        guard let (old, last) = previous, time > last, time - last < 4,
            next.downloadTotal >= old.downloadTotal, next.uploadTotal >= old.uploadTotal
        else {
            return Frame(snapshot: next, rate: Rate(), speeds: [:])
        }
        let dt = time - last
        let index = Dictionary((old.connections ?? []).map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
        var speeds: [String: Rate] = [:]
        for flow in next.connections ?? [] {
            let prior = index[flow.id]
            speeds[flow.id] = Rate(
                flow.download - (prior?.download ?? 0), flow.upload - (prior?.upload ?? 0), dt)
        }
        return Frame(
            snapshot: next,
            rate: Rate(
                next.downloadTotal - old.downloadTotal,
                next.uploadTotal - old.uploadTotal, dt), speeds: speeds)
    }
}

public enum Demo {
    public static func snapshot(_ tick: Int) -> Snapshot {
        let specs = [
            ("Safari", "video.example", 5_600_000), ("Xcode", "packages.example", 1_800_000),
            ("Safari", "static.example", 610000), ("Terminal", "git.example", 230000),
            ("Mail", "mail.example", 42000), ("Music", "audio.example", 140000),
        ]
        let flows = specs.enumerated().map { i, spec in
            let t = Double(tick)
            let offset = Double(i)
            let bytes = Double(spec.2) * (t + 2.8 * sin(t / 4 + offset) + 0.18 * sin(t * 1.5 + offset))
            let info = Flow.Metadata(
                host: spec.1, destinationIP: "192.0.2.\(i+1)", destinationPort: "443",
                processPath: "/Applications/\(spec.0).app/Contents/MacOS/\(spec.0)", network: "tcp")
            return Flow(
                id: String(i), metadata: info, download: Int64(bytes), upload: Int64(bytes / Double(5 + i)),
                chains: [i % 3 == 1 ? "direct" : "proxy"], rule: "示例规则")
        }
        return Snapshot(
            downloadTotal: flows.reduce(0) { $0 + $1.download },
            uploadTotal: flows.reduce(0) { $0 + $1.upload }, connections: flows)
    }
}
