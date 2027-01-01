import Foundation
import Testing

@testable import Monitor

@Test func sampling() {
    var meter = Meter()
    let first = Demo.snapshot(100)
    let next = Demo.snapshot(101)
    #expect(meter.sample(first, at: 1).rate == Rate())
    let frame = meter.sample(next, at: 3)
    #expect(frame.rate.down == Double(next.downloadTotal - first.downloadTotal) / 2)
    #expect(frame.rows(.app).count == 5)
    let totals = frame.rows(.app, totals: true)
    #expect(totals.first?.name == "Safari")
    #expect(totals.reduce(0) { $0 + $1.downloaded } == Double(next.downloadTotal))
    #expect(totals.reduce(0) { $0 + $1.uploaded } == Double(next.uploadTotal))
    #expect(frame.rows(.app, query: "safari").first?.flows.count == 2)
    #expect(frame.rows(.connection, query: "192.0.2.1").count == 1)
    #expect(frame.rows(.host).count == 6)
    #expect(frame.rows(.ip).count == 6)
    #expect(frame.rows(.app).reduce(0) { $0 + $1.rate.down } == frame.rate.down)
}

@Test func resets() {
    var meter = Meter()
    _ = meter.sample(Demo.snapshot(100), at: 1)
    #expect(meter.sample(Demo.snapshot(200), at: 101).rate == Rate())
    #expect(meter.sample(Demo.snapshot(100), at: 102).rate == Rate())
    #expect(meter.sample(Demo.snapshot(101), at: 102).rate == Rate())
}

@Test func emptyConnections() throws {
    let data = Data(#"{"downloadTotal":0,"uploadTotal":0,"connections":null}"#.utf8)
    let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
    var meter = Meter()
    #expect(meter.sample(snapshot, at: 0).rows(.ip).isEmpty)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["SINGSCOPE_TEST_PORT"] != nil))
func liveCore() async throws {
    let env = ProcessInfo.processInfo.environment
    let port = try #require(UInt16(env["SINGSCOPE_TEST_PORT"] ?? ""))
    let api = Controller(port: port, secret: try #require(env["SINGSCOPE_TEST_SECRET"]))
    #expect(await api.alive())
    try await api.traffic { rate in
        #expect(rate.down > 0)
        return false
    }
    let before = try await api.read()
    try await Task.sleep(for: .milliseconds(600))
    let after = try await api.read()
    #expect(after.downloadTotal > before.downloadTotal)
    #expect(after.connections?.first?.ip == "127.0.0.1")
    #expect(after.connections?.first?.chains?.contains("direct") == true)
    #expect(await api.receivingTraffic(on: "direct"))
    let id = try #require(after.connections?.first?.id)
    try await api.closeConnection(id)
    try await Task.sleep(for: .milliseconds(200))
    #expect(try await (api.read().connections ?? []).isEmpty)
    let history = try await api.monitor(after: nil)
    #expect(history.session != nil && after.session == nil)
    let closed = try #require(history.closed?.first)
    #expect(closed.flow.id == id && closed.time > 0 && closed.flow.download > 0)
    #expect(history.appTotals?.values.reduce(Int64(0)) { $0 + $1[0] } == closed.flow.download)
    let unchanged = try await api.monitor(after: id)
    #expect(unchanged.session == history.session && (unchanged.closed ?? []).isEmpty)
    #expect(unchanged.appTotals == history.appTotals)
    #expect(await api.resetConnections())
    try await Task.sleep(for: .milliseconds(200))
    #expect(try await (api.read().connections ?? []).isEmpty)
    #expect(await api.alive())
    await #expect(throws: URLError.self) { _ = try await Controller(port: port, secret: "invalid").read() }
}

@Test func onlyCountDefaultRouteAfterWake() throws {
    let prior = Demo.snapshot(100)
    let later = Demo.snapshot(101)
    #expect(later.receivedData(since: prior, on: "proxy"))
    #expect(!later.receivedData(since: later, on: "proxy"))
    let directOnly = Snapshot(
        downloadTotal: later.downloadTotal, uploadTotal: 0,
        connections: later.connections?.filter { $0.outbound == "direct" })
    #expect(!directOnly.receivedData(since: prior, on: "proxy"))
    #expect(directOnly.receivedData(since: prior, on: "direct"))
    let selected = try JSONDecoder().decode(
        Snapshot.self,
        from: Data(
            #"{"downloadTotal":8,"uploadTotal":0,"connections":[{"id":"s","metadata":{},"download":8,"upload":0,"chains":["direct","group"]}]}"#
                .utf8))
    #expect(selected.connections?.first?.outbound == "group → direct")
    #expect(selected.receivedData(since: prior, on: "group"))
    #expect(!selected.receivedData(since: prior, on: "direct"))
}

@Test func appBundleAndFormattingAndDashboards() {
    let flow = Demo.snapshot(100).connections![0]
    #expect(flow.appBundlePath == "/Applications/Safari.app")
    #expect(Format.compactSpeed(0) == "0 B/s")
    #expect(Format.compactSpeed(512) == "512 B/s")
    #expect(Format.compactSpeed(1500) == "2 KB/s")
    #expect(Format.compactSpeed(36_000) == "36 KB/s")
    #expect(Format.compactSpeed(5_400_000) == "5.4 MB/s")
    #expect(Format.compactSpeed(24_000_000) == "24 MB/s")
    #expect(Format.bytes(1_500_000) == "1.5 MB")
    #expect(
        WebDashboard.zashboard.localURL(port: 19092, secret: "abc")?.absoluteString
            == "http://127.0.0.1:19092/ui/#/setup?hostname=127.0.0.1&port=19092&secret=abc")
    #expect(
        WebDashboard.metacubexd.localURL(port: 19092, secret: "abc")?.absoluteString.hasPrefix(
            "http://127.0.0.1:19092/ui/") == true)
    #expect(
        WebDashboard.yacd.localURL(port: 19092, secret: "abc")?.absoluteString.hasPrefix(
            "http://127.0.0.1:19092/ui/") == true)
    #expect(WebDashboard.zashboard.downloadURL.host == "github.com")
}

@Test func closedAndActiveAccounting() throws {
    var meter = Meter()
    let snapshot = Demo.snapshot(160, withHistory: true)
    _ = meter.sample(snapshot, at: 10)
    let frame = meter.sample(snapshot, at: 11)
    #expect(frame.recent.count == 6)
    #expect(meter.cursor == "closed-0")
    #expect(frame.rows(.recent, query: "domain_suffix").count == 6)
    #expect(frame.rows(.recent, query: "192.0.2.1").first?.outbound == "proxy → edge")
    #expect(frame.rows(.recent).first?.id == "closed-0")
    #expect(frame.rows(.recent).last?.id == "closed-5")
    let all = frame.rows(.app, totals: true)
    let inactive = try #require(all.first { $0.name == "Notes" })
    #expect(inactive.downloaded == 12_000_000 && inactive.flows.isEmpty)
    #expect(frame.rows(.app, query: "Notes").isEmpty)
    #expect(all.reduce(0) { $0 + $1.downloaded } == Double(snapshot.downloadTotal))
    #expect(all.reduce(0) { $0 + $1.uploaded } == Double(snapshot.uploadTotal))
    let fresh = Snapshot(
        downloadTotal: snapshot.downloadTotal + 1, uploadTotal: snapshot.uploadTotal,
        connections: nil, session: "newCore")
    let reset = meter.sample(fresh, at: 12)
    #expect(reset.newSession && reset.recent.isEmpty && meter.cursor == nil && !reset.hasRate)
}

@Test func boundedCloseHistory() throws {
    var meter = Meter()
    let template = try #require(Demo.snapshot(100).connections?.first)
    for start in [0, 120] {
        let batch = (start..<(start + 120)).reversed().map { i in
            ClosedFlow(
                flow: Flow(
                    id: String(i), metadata: template.metadata, download: 1, upload: 1,
                    chains: nil, rule: nil), time: Int64(i))
        }
        let snapshot = Snapshot(downloadTotal: 1, uploadTotal: 1, connections: nil, closed: batch)
        _ = meter.sample(snapshot, at: Double(start))
    }
    let frame = meter.sample(Snapshot(downloadTotal: 1, uploadTotal: 1, connections: nil), at: 121)
    #expect(frame.recent.count == 200)
    #expect(frame.recent.last?.flow.id == "40")
    #expect(meter.cursor == "239")
}

@Test func sortsAndPinsLiveRows() {
    var meter = Meter()
    let frame = meter.sample(Demo.snapshot(100), at: 1)
    var order = RowOrder()
    order.select(.count)
    #expect(frame.rows(.app, order: order).first?.id == "Safari")
    order.select(.download)
    #expect(frame.rows(.app, totals: true, order: order).first?.id == "Safari")
    order.select(.download)
    #expect(frame.rows(.app, totals: true, order: order).last?.id == "Safari")
    let pinned = frame.rows(.app, totals: true, order: order, pin: ("Safari", 1))
    #expect(pinned[1].id == "Safari" && pinned.count == 5)
    order.select(.name)
    #expect(frame.rows(.app, order: order).first?.name == "Mail")
    order.select(.upload)
    #expect(frame.rows(.app, totals: true, order: order).first?.id == "Safari")
}

@Test func chartHistoryTracksTimeAcrossGaps() {
    var history = RateHistory()
    for second in 0...70 { history.append(Rate(), at: second) }
    history.append(Rate(10, 1, 1), at: 70)
    #expect(history.points.count == 60)
    #expect(history.points.last?.rate.down == 10)
    history.append(Rate(), at: 75)
    #expect(history.points.first?.segment != history.points.last?.segment)
    history.append(Rate(), at: 145)
    #expect(history.points.count == 1)
}
