import Foundation

private final class LocalOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public struct Controller: Sendable, Equatable {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForResource = 3
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
    }()
    public let port: UInt16
    private let secret: String
    public init(port: UInt16, secret: String) {
        self.port = port
        self.secret = secret
    }
    public func read() async throws -> Snapshot {
        try JSONDecoder().decode(Snapshot.self, from: await fetch("/connections"))
    }

    public func monitor(after cursor: String?) async throws -> Snapshot {
        var req = try request("/connections")
        req.setValue(cursor ?? "initial", forHTTPHeaderField: "X-SingScope-History")
        return try JSONDecoder().decode(Snapshot.self, from: await fetch(req))
    }

    public func alive() async -> Bool {
        guard let data = try? await fetch("/version"),
            let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let version = response["version"] as? String
        else { return false }
        return version.hasPrefix("sing-box ")
    }

    // A flow that is still receiving data should survive a spurious change
    // notification. Only take these full snapshots after a wake or path event.
    public func receivingTraffic(on outbound: String) async -> Bool {
        guard let before = try? await read() else { return false }
        do { try await Task.sleep(for: .seconds(1)) } catch { return false }
        guard let after = try? await read() else { return false }
        return after.receivedData(since: before, on: outbound)
    }

    /// Explicit user reset, or a single reset after a confirmed stale path.
    public func resetConnections() async -> Bool {
        (try? await fetch("/connections", method: "DELETE")) != nil
    }

    public func closeConnection(_ id: String) async throws {
        guard UUID(uuidString: id) != nil else { throw URLError(.badURL) }
        _ = try await fetch("/connections/" + id, method: "DELETE")
    }

    private static let stream: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 5
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
    }()

    public func traffic(_ update: @Sendable (Rate) async -> Bool) async throws {
        struct Tick: Decodable { let up, down: Int64 }
        let (bytes, response) = try await Self.stream.bytes(for: request("/traffic"))
        defer { bytes.task.cancel() }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        for try await line in bytes.lines {
            try Task.checkCancellation()
            let tick = try JSONDecoder().decode(Tick.self, from: Data(line.utf8))
            if !(await update(Rate(tick.down, tick.up, 1))) { return }
        }
        throw URLError(.networkConnectionLost)
    }

    private func request(_ path: String, method: String = "GET") throws -> URLRequest {
        var parts = URLComponents()
        parts.scheme = "http"
        parts.host = "127.0.0.1"
        parts.port = Int(port)
        parts.path = path
        guard let url = parts.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if !secret.isEmpty { request.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization") }
        return request
    }

    private func fetch(_ path: String, method: String = "GET") async throws -> Data {
        try await fetch(request(path, method: method))
    }

    private func fetch(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await Self.session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == (request.httpMethod == "DELETE" ? 204 : 200) else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}
