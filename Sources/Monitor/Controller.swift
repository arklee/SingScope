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

    /// Only the daemon calls this on its own authenticated controller.
    public func resetConnections() async -> Bool {
        (try? await fetch("/connections", method: "DELETE")) != nil
    }

    public func resolves(_ host: String) async -> Bool {
        func query(_ type: String) async -> Bool {
            guard let data = try? await fetch("/dns/query", query: ["name": host, "type": type]),
                let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                result["Status"] as? Int == 0, let answers = result["Answer"] as? [[String: Any]]
            else { return false }
            return answers.contains { ($0["type"] as? Int) == (type == "A" ? 1 : 28) }
        }
        if await query("A") { return true }
        return await query("AAAA")
    }

    public func reachable(_ tag: String, url: URL) async -> Bool {
        guard url.scheme == "https", !tag.isEmpty, !tag.contains("/"), tag != ".", tag != ".." else {
            return false
        }
        return
            (try? await fetch(
                "/proxies/" + tag + "/delay",
                query: ["url": url.absoluteString, "timeout": "2400"])) != nil
    }

    private func fetch(_ path: String, method: String = "GET", query: [String: String] = [:]) async throws
        -> Data
    {
        var parts = URLComponents()
        parts.scheme = "http"
        parts.host = "127.0.0.1"
        parts.port = Int(port)
        parts.path = path
        if !query.isEmpty { parts.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let url = parts.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if !secret.isEmpty { request.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await Self.session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == (method == "DELETE" ? 204 : 200) else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}
