import Foundation
import Testing

@testable import TunnelKit

private typealias Object = [String: Any]
private let single = Data(#"{"outbounds":[{"type":"direct","tag":"one"}]}"#.utf8)
private let binary = ProcessInfo.processInfo.environment["SINGSCOPE_CHECK"]

@Test func singleAndMultipleOutbounds() throws {
    let plan = try TunnelProfile.prepare(single, secret: "test")
    #expect(plan.final == "one" && plan.ruleCount == 0)
    let multiple = Data(#"{"outbounds":[{"type":"direct","tag":"a"},{"type":"direct","tag":"b"}]}"#.utf8)
    #expect(throws: TunnelError.self) { try TunnelProfile.prepare(multiple, secret: "test") }
}

@Test func explicitPolicyAndDNS() throws {
    let raw = Data(
        """
        {"log":{"level":"info","timestamp":true},"outbounds":[{"type":"direct","tag":"one"}],
         "dns":{"servers":[{"type":"local","tag":"system"},
           {"type":"https","tag":"remote","server":"192.0.2.1","server_port":443,
            "path":"/dns-query","tls":{"server_name":"example.org"}}],
           "rules":[{"domain_suffix":"example.org","server":"remote"}],"final":"system"},
         "route":{"default_domain_resolver":"system","rules":[
           {"action":"sniff"},{"protocol":"dns","action":"hijack-dns"},
           {"port":[80,443],"network":"tcp","outbound":"one"},{"port":22,"action":"reject"}]}}
        """.utf8)
    let plan = try TunnelProfile.prepare(raw, secret: "test")
    #expect(plan.ruleCount == 4 && plan.dnsCount == 2)
    for bytes in [plan.config, try plan.localTrial()] {
        let doc = try #require(JSONSerialization.jsonObject(with: bytes) as? Object)
        let route = try #require(doc["route"] as? Object)
        #expect((route["rules"] as? [Object])?.count == 4)
        #expect(route["default_domain_resolver"] as? String == "system")
        #expect((doc["log"] as? Object)?["timestamp"] as? Bool == true)
        #expect(((doc["dns"] as? Object)?["rules"] as? [Object])?.first?["server"] as? String == "remote")
        if let binary { try CoreCheck.validate(bytes, binary: URL(fileURLWithPath: binary)) }
    }
}

@Test func denyUnsafeResolversAndUnknownPolicies() throws {
    var root = try #require(JSONSerialization.jsonObject(with: single) as? Object)
    for server: Object in [
        ["type": "hosts", "tag": "dns", "path": "/tmp/file"],
        ["type": "https", "tag": "dns", "server": "192.0.2.1", "tls": ["certificate_path": "/tmp/file"]],
        ["type": "udp", "tag": "dns", "server": "example.org"],
        ["type": "udp", "tag": "dns", "server": "192.0.2.1", "detour": "one"],
        ["type": "udp", "tag": "dns", "server": "192.0.2.1", "server_port": true],
    ] {
        root["dns"] = ["servers": [server]]
        let raw = try JSONSerialization.data(withJSONObject: root)
        #expect(throws: TunnelError.self) { try TunnelProfile.prepare(raw, secret: "test") }
    }
    let extra = Data(#"{"experimental":{"clash_api":{},"cache_file":{"path":"foo"}}}"#.utf8)
    #expect(throws: TunnelError.self) { try ProfileStore.normalize(extra) }
}

@Test(.enabled(if: binary != nil))
func previewSaveRestoreAndRejectStale() async throws {
    let fm = FileManager.default
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let store = ProfileStore(directory: dir, binary: URL(fileURLWithPath: try #require(binary)))
    let source = dir.appending(path: "selected.json")
    let target = dir.appending(path: "tun.json")
    let backup = dir.appending(path: "tun.previous.json")
    let full = Data(
        """
        {"inbounds":[{"type":"mixed","listen":"0.0.0.0"}],"experimental":{"clash_api":{"secret":"not-imported"}},
         "route":{"auto_detect_interface":false},"outbounds":[{"tag":"one","type":"direct"}]}
        """.utf8)
    try full.write(to: source)
    let candidate = try await store.preview(source: source)
    #expect(candidate.summary.contains("inbounds") && candidate.summary.contains("experimental.clash_api"))
    #expect(!candidate.summary.contains("not-imported"))
    #expect(!fm.fileExists(atPath: target.path))
    #expect(try Data(contentsOf: source) == full)
    try single.write(to: source)
    try await store.save(candidate)
    let imported = try Data(contentsOf: target)
    #expect(imported != single)
    let doc = try #require(JSONSerialization.jsonObject(with: imported) as? Object)
    #expect(doc["inbounds"] == nil && doc["experimental"] == nil)
    #expect((doc["route"] as? Object)?["auto_detect_interface"] == nil)
    #expect(try await store.checked().plan.final == "one")
    let stale = try await store.preview(source: source)
    try TunnelProfile.example.write(to: target)
    await #expect(throws: TunnelError.self) { try await store.save(stale) }
    #expect(try Data(contentsOf: target) == TunnelProfile.example)
    let replace = try await store.preview(source: source)
    try await store.save(replace)
    #expect(try Data(contentsOf: target) == single)
    #expect(try Data(contentsOf: backup) == TunnelProfile.example)
    for file in [target, backup] {
        #expect(try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
    }
    let undo = try await store.preview(source: nil)
    try await store.save(undo)
    #expect(try Data(contentsOf: target) == TunnelProfile.example)
    #expect(try Data(contentsOf: backup) == single)
    for invalid in [
        Data("{".utf8), Data(count: TunnelProfile.limit + 1),
        Data(#"{"outbounds":[{"type":"direct","tag":"x","bad_field":"y"}]}"#.utf8),
    ] {
        try invalid.write(to: source)
        await #expect(throws: (any Error).self) { try await store.preview(source: source) }
        #expect(try Data(contentsOf: target) == TunnelProfile.example)
        #expect(try Data(contentsOf: backup) == single)
    }
}
