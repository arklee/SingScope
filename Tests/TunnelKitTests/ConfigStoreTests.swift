import Foundation
import Testing

@testable import TunnelKit

private typealias Object = [String: Any]
private let single = Data(#"{"outbounds":[{"type":"direct","tag":"one"}]}"#.utf8)
private let binary = ProcessInfo.processInfo.environment["SINGSCOPE_CHECK"]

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
    let prepared = try TunnelProfile.prepare(
        data, options: .init(tunEnabled: true, mixedPort: 7890, secret: "new"))
    let generated = try #require(JSONSerialization.jsonObject(with: prepared.config) as? Object)
    for key in ["route", "log", "dns", "outbounds"] {
        #expect((original[key] as? NSObject)?.isEqual(generated[key]) == true)
    }
    let exp = try #require(generated["experimental"] as? Object)
    #expect((exp["cache_file"] as? Object)?["path"] as? String == "cache.db")
    #expect((exp["clash_api"] as? Object)?["default_mode"] as? String == "rule")
}

@Test(.enabled(if: binary != nil))
func nativeCheckValidatesPreparedConfigs() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let bin = URL(fileURLWithPath: try #require(binary))
    let store = ConfigStore(directory: dir, binary: bin)
    let raw = Data(
        """
        {"outbounds":[{"type":"direct","tag":"direct"}],"route":{
         "rule_set":[{"type":"local","tag":"test-domain","format":"source","path":"sites.json"}],
         "rules":[{"rule_set":"test-domain","outbound":"direct"}]}}
        """.utf8)
    try raw.write(to: dir.appending(path: "config.json"))
    let opts = TunnelProfile.RuntimeOptions(tunEnabled: false, mixedPort: 7890, secret: "test-secret")
    await #expect(throws: TunnelError.self) { try await store.checked(options: opts) }
    try Data(#"{"version":3,"rules":[{"domain_suffix":"example.org"}]}"#.utf8)
        .write(to: dir.appending(path: "sites.json"))
    let verified = try await store.checked(options: opts)
    #expect(verified.raw == raw)
    #expect(verified.plan.mixedPort == 7890)
    #expect(!verified.plan.tunEnabled)
}

@Test(.enabled(if: binary != nil))
func previewSaveRestoreAndRejectStale() async throws {
    let fm = FileManager.default
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let store = ConfigStore(directory: dir, binary: URL(fileURLWithPath: try #require(binary)))
    let source = dir.appending(path: "selected.json")
    let target = dir.appending(path: "config.json")
    let backup = dir.appending(path: "config.previous.json")
    let opts = TunnelProfile.RuntimeOptions(tunEnabled: true, mixedPort: 7890, secret: "test-secret")

    try single.write(to: source)
    let candidate = try await store.preview(source: source, options: opts)
    #expect(!fm.fileExists(atPath: target.path))
    try await store.save(candidate)
    #expect(try Data(contentsOf: target) == single)

    let stale = try await store.preview(source: source, options: opts)
    try TunnelProfile.example.write(to: target)
    await #expect(throws: TunnelError.self) { try await store.save(stale) }
    #expect(try Data(contentsOf: target) == TunnelProfile.example)

    let replace = try await store.preview(source: source, options: opts)
    try await store.save(replace)
    #expect(try Data(contentsOf: target) == single)
    #expect(try Data(contentsOf: backup) == TunnelProfile.example)
    for file in [target, backup] {
        #expect(try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
    }

    let undo = try await store.preview(source: nil, options: opts)
    try await store.save(undo)
    #expect(try Data(contentsOf: target) == TunnelProfile.example)
    #expect(try Data(contentsOf: backup) == single)

    for invalid in [
        Data("{".utf8), Data(count: TunnelProfile.limit + 1),
        Data(#"{"outbounds":[{"type":"direct","tag":"x","bad_field":"y"}]}"#.utf8),
    ] {
        try invalid.write(to: source)
        await #expect(throws: (any Error).self) {
            try await store.preview(source: source, options: opts)
        }
        #expect(try Data(contentsOf: target) == TunnelProfile.example)
        #expect(try Data(contentsOf: backup) == single)
    }
}

@Test(.enabled(if: binary != nil))
func nativeFailureAndComments() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let bin = URL(fileURLWithPath: try #require(binary))
    let store = ConfigStore(directory: dir, binary: bin)
    let file = dir.appending(path: "source.jsonc")
    let raw = Data(("{ // untouched\n" + #""outbounds":[{"type":"direct","tag":"one"}]}"#).utf8)
    try raw.write(to: file)
    let opts = TunnelProfile.RuntimeOptions(tunEnabled: false, mixedPort: 7890, secret: "s")
    let candidate = try await store.preview(source: file, options: opts)
    try await store.save(candidate)
    #expect(try await store.checked(options: opts).raw == raw)
    do {
        try CoreCheck.validate(Data(#"{"bad_field":true}"#.utf8), binary: bin)
        Issue.record("invalid field accepted")
    } catch { #expect(error.localizedDescription.contains("bad_field")) }
}

@Test(.enabled(if: binary != nil))
func firstImportCreatesDirectoryBeforePreflight() async throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let src = dir.appending(path: "source.json")
    let fresh = dir.appending(path: "SingScope")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try TunnelProfile.example.write(to: src)
    let store = ConfigStore(directory: fresh, binary: URL(fileURLWithPath: try #require(binary)))
    let candidate = try await store.preview(
        source: src, options: .init(tunEnabled: false, secret: "test"))
    #expect(await store.status().exists == false)
    try await store.save(candidate)
    #expect(try Data(contentsOf: fresh.appending(path: "config.json")) == TunnelProfile.example)
}
