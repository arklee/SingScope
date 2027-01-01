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
        WebDashboard.zashboard.url(port: 19092, secret: "abc")?.absoluteString.contains("19092") == true)
    #expect(
        WebDashboard.metacubexd.url(port: 19092, secret: "abc")?.absoluteString.contains("abc") == true)
    #expect(
        WebDashboard.yacd.url(port: 19092, secret: "abc")?.absoluteString.contains("yacd") == true)
    #expect(WebDashboard.local.url(port: 19092, secret: "abc")?.absoluteString == "http://127.0.0.1:19092/ui/")
}
