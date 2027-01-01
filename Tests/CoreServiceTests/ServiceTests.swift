import Darwin
import Foundation
import Testing

@testable import CoreService

@Test func profileIsolation() throws {
    let raw = LocalProfile.example()
    let profile = try LocalProfile(raw, apiPort: 19091)
    #expect(profile.ports == [17890])
    #expect(profile.controller.port == 19091)
    #expect(profile.data != raw)
    #expect(try LocalProfile(raw, apiPort: 19091).data != profile.data)
    #expect(try LocalProfile(profile.data, apiPort: 12345, existing: true).data == profile.data)
    #expect(throws: ServiceError.self) { try LocalProfile(raw, apiPort: 17890) }
}

@Test func rejectNetworkChanges() {
    let sample = String(decoding: LocalProfile.example(), as: UTF8.self)
    for content in [
        sample.replacingOccurrences(of: "17890", with: "17890, \"Set_System_Proxy\": true"),
        sample.replacingOccurrences(of: "mixed", with: "tun"),
        sample.replacingOccurrences(of: "127.0.0.1", with: "0.0.0.0"),
        sample.replacingOccurrences(of: "17890", with: "17890, \"set_system_proxy\": true"),
        sample.replacingOccurrences(
            of: "\"log\"",
            with: "\"experimental\":{\"clash_api\":{\"external_controller\":\"0.0.0.0:9090\"}},\"log\""),
    ] {
        #expect(throws: ServiceError.self) { try LocalProfile(Data(content.utf8), apiPort: 19091) }
    }
}

private func listener() throws -> (Int32, UInt16) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    var size = socklen_t(addr.sin_len)
    try withUnsafeMutablePointer(to: &addr) { ptr in
        try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            guard bind(fd, $0, size) == 0, listen(fd, 1) == 0, getsockname(fd, $0, &size) == 0 else {
                close(fd)
                throw ServiceError("bind failed")
            }
        }
    }
    return (fd, UInt16(bigEndian: addr.sin_port))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["SINGSCOPE_AGENT_TEST"] != nil))
func agentLifecycle() async throws {
    let binary = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["SINGSCOPE_AGENT_TEST"]))
    let id = UUID().uuidString
    let dir = URL.temporaryDirectory.appending(path: "SingScope-test-" + id)
    let label = "local.arkli.SingScope.test." + id
    let (occupiedFD, occupied) = try listener()
    defer { close(occupiedFD) }
    let (apiFD, api) = try listener()
    let (proxyFD, proxy) = try listener()
    close(apiFD)
    close(proxyFD)
    func client() -> CoreService {
        CoreService(directory: dir, executable: binary, label: label, port: api)
    }
    let service = client()
    let file = try await service.editableFile()
    do {
        try LocalProfile.example(port: proxy).write(to: file)
        _ = try await service.check()
        #expect(try await service.current() == nil)
        _ = try await service.apply()
        let second = client()
        let running = try await second.current()
        let active = try #require(running)
        _ = try await active.controller.read()
        let conflict = String(decoding: LocalProfile.example(port: proxy), as: UTF8.self)
            .replacingOccurrences(
                of: "\"log\"",
                with:
                    "\"experimental\":{\"clash_api\":{\"external_controller\":\"127.0.0.1:\(occupied)\"}},\"log\""
            )
        try Data(conflict.utf8).write(to: file)
        do {
            _ = try await second.apply()
            Issue.record("Occupied API port accepted")
        } catch {
            #expect(error.localizedDescription.contains("控制器端口"))
        }
        _ = try await active.controller.read()
        let invalid = String(decoding: LocalProfile.example(port: proxy), as: UTF8.self)
            .replacingOccurrences(of: "\"type\": \"direct\"", with: "\"type\": \"unknown-outbound\"")
        try Data(invalid.utf8).write(to: file)
        await #expect(throws: ServiceError.self) { try await second.apply() }
        _ = try await active.controller.read()
        try LocalProfile.example(port: occupied).write(to: file)
        do {
            _ = try await second.apply()
            Issue.record("Occupied port accepted")
        } catch {
            #expect(error.localizedDescription.contains("已恢复"))
        }
        _ = try await active.controller.read()
        try LocalProfile.example(port: proxy).write(to: file)
        let new = try await second.apply()
        _ = try await new.controller.read()
        await #expect(throws: URLError.self) { try await active.controller.read() }
        try await second.stop()
        #expect(try await service.current() == nil)
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "active.json").path))
        let original = try Data(contentsOf: file)
        let trial = Data(String(decoding: original, as: UTF8.self)
            .replacingOccurrences(of: #""tag": "local""#, with: #""tag": "_singscope_trial""#).utf8)
        let session = try await service.apply(trial: trial)
        #expect(session.isTrial)
        _ = try await session.controller.read()
        #expect(try await second.current()?.isTrial == true)
        await #expect(throws: ServiceError.self) { try await second.apply(trial: trial) }
        try await second.stop()
        #expect(try Data(contentsOf: file) == original)
        #expect(try await service.current() == nil)
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "active.json").path))
        try FileManager.default.removeItem(at: dir)
    } catch {
        print("Test directory:", dir.path)
        try? await service.stop()
        throw error
    }
}
