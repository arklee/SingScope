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
    let first = try TunnelProfile.prepare(multiple, secret: "test")
    #expect(first.final == "a")
    let generated = try #require(JSONSerialization.jsonObject(with: first.config) as? Object)
    #expect((generated["route"] as? Object)?["final"] == nil)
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

@Test func nativePolicyPassesThrough() throws {
    let data = Data(
        """
        {"log":{"level":"warn","output":"test.log"},
         "experimental":{"cache_file":{"enabled":true,"path":"cache.db"},"clash_api":{"secret":"old","default_mode":"rule"}},
         "dns":{"servers":[{"type":"hosts","tag":"hosts","path":"hosts.txt"}]},
         "outbounds":[{"type":"direct","tag":"direct"}],
         "route":{"find_process":false,"auto_detect_interface":false,
           "rule_set":[{"type":"remote","tag":"sample","url":"https://example.invalid/sample.srs"}],
           "rules":[{"rule_set":"sample","action":"route","outbound":"direct"}]}}
        """.utf8)
    let original = try #require(JSONSerialization.jsonObject(with: data) as? Object)
    let (normalized, removed) = try ProfileStore.normalize(data)
    #expect(removed == ["experimental.clash_api.secret"])
    let prepared = try TunnelProfile.prepare(normalized, secret: "new")
    for bytes in [prepared.config, try prepared.localTrial()] {
        let generated = try #require(JSONSerialization.jsonObject(with: bytes) as? Object)
        for key in ["route", "log", "dns", "outbounds"] {
            #expect((original[key] as? NSObject)?.isEqual(generated[key]) == true)
        }
        let exp = try #require(generated["experimental"] as? Object)
        #expect((exp["cache_file"] as? Object)?["path"] as? String == "cache.db")
        #expect((exp["clash_api"] as? Object)?["default_mode"] as? String == "rule")
    }
}

@Test(.enabled(if: binary != nil))
func nativeRuleFilesRelativeToProfile() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = ProfileStore(directory: dir, binary: URL(fileURLWithPath: try #require(binary)))
    let raw = Data(
        """
        {"outbounds":[{"type":"direct","tag":"direct"}],"route":{
         "rule_set":[{"type":"local","tag":"test-domain","format":"source","path":"sites.json"}],
         "rules":[{"rule_set":"test-domain","outbound":"direct"}]}}
        """.utf8)
    try raw.write(to: dir.appending(path: "tun.json"))
    await #expect(throws: TunnelError.self) { try await store.checked() }
    try Data(#"{"version":3,"rules":[{"domain_suffix":"example.org"}]}"#.utf8)
        .write(to: dir.appending(path: "sites.json"))
    let verified = try await store.checked()
    #expect(verified.raw == raw)
    #expect(verified.plan.ruleCount == 1)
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
    #expect((doc["route"] as? Object)?["auto_detect_interface"] as? Bool == false)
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
