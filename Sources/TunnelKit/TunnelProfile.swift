import Foundation

public struct TunnelError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum TunnelProfile {
    public static let port: UInt16 = 19092
    public static let address = "172.29.255.1"
    public static let address6 = "fd8a:7c31:6d25::1"
    public static let limit = 8 * 1024 * 1024
    public static let example = Data(
        """
        {
          "outbounds": [{ "type": "direct", "tag": "direct" }],
          "route": { "final": "direct" }
        }
        """.utf8)

    typealias Object = [String: Any]

    public struct Probe: Sendable {
        public let url: URL
        public let final: String
        public let direct: String
    }

    public static func render(_ data: Data, secret: String) throws -> Data {
        try prepare(data, secret: secret).config
    }

    public struct Prepared: Sendable {
        public let config: Data
        public let probe: Probe?
        public let final: String
        public let kind: String
        public let ruleCount: Int
        public let dnsCount: Int
        public let outboundCount: Int
        public let insecureTLS: Bool

        public var summary: String {
            let mode =
                kind == "direct" ? "默认直连" : kind == "selector" ? "默认使用选择组" : "默认出站 " + kind.uppercased()
            return "\(mode) · \(outboundCount) 个出站 · \(ruleCount) 条路由规则 · \(dnsCount) 个 DNS"
        }

        fileprivate let trial: Data
        public func localTrial() throws -> Data { trial }
    }

    // Only strip the settings we actually replace. All policy fields, including
    // rule_set, are passed to sing-box without a second schema in Swift.
    static func source(_ data: Data) throws -> (Object, [String]) {
        guard data.count <= limit, var root = try JSONSerialization.jsonObject(with: data) as? Object else {
            throw TunnelError("请提供 JSON 对象，最大 8 MB。")
        }
        var managed: [String] = []
        if root.removeValue(forKey: "inbounds") != nil { managed.append("inbounds") }
        if var exp = root["experimental"] as? Object, var api = exp["clash_api"] as? Object {
            for key in ["external_controller", "secret"] {
                if api.removeValue(forKey: key) != nil { managed.append("experimental.clash_api." + key) }
            }
            if api.isEmpty { exp.removeValue(forKey: "clash_api") } else { exp["clash_api"] = api }
            if exp.isEmpty { root.removeValue(forKey: "experimental") } else { root["experimental"] = exp }
        }
        return (root, managed)
    }

    public static func prepare(_ data: Data, secret: String) throws -> Prepared {
        var (root, _) = try source(data)
        guard !secret.isEmpty, var route = (root["route"] ?? Object()) as? Object,
            var exp = (root["experimental"] ?? Object()) as? Object,
            var api = (exp["clash_api"] ?? Object()) as? Object
        else {
            throw TunnelError("route、experimental 和 clash_api 需要 JSON 对象。")
        }
        let nodes = root["outbounds"] as? [Object] ?? []
        let endpoints = root["endpoints"] as? [Object] ?? []
        let all = nodes + endpoints
        let final = route["final"] as? String ?? all.first?["tag"] as? String ?? ""
        let kind = all.first(where: { $0["tag"] as? String == final })?["type"] as? String ?? "auto"
        let dns = root["dns"] as? Object
        let recovery = root.removeValue(forKey: "recovery_url")
        if route["find_process"] == nil { route["find_process"] = true }
        root["route"] = route
        root["inbounds"] = [
            ["type": "mixed", "tag": "_singscope_trial", "listen": "127.0.0.1", "listen_port": 17890]
                as Object
        ]
        let trial = try JSONSerialization.data(
            withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])

        var outputs = nodes
        var probe: Probe?
        if let raw = recovery {
            guard let text = raw as? String, text.utf8.count <= 1024,
                let url = URL(string: text), url.scheme == "https", let host = url.host, !host.isEmpty,
                url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                !final.isEmpty, !final.contains("/"), final != ".", final != ".."
            else {
                throw TunnelError("recovery_url 需要 HTTPS 地址，不能包含凭据、参数或片段。出站名不能含斜线。")
            }
            let direct = "_singscope_direct_probe"
            guard !outputs.contains(where: { $0["tag"] as? String == direct }) else {
                throw TunnelError("出站名与恢复检测保留名称冲突。")
            }
            outputs.append(["type": "direct", "tag": direct])
            root["outbounds"] = outputs
            probe = Probe(url: url, final: final, direct: direct)
        }
        let tun: Object = [
            "type": "tun", "tag": "tun-in", "address": [address + "/30", address6 + "/126"],
            "mtu": 1400, "auto_route": true, "dns_mode": "disabled",
            "route_address": ["0.0.0.0/1", "128.0.0.0/1", "::/1", "8000::/1"],
        ]
        if route["auto_detect_interface"] == nil && route["default_interface"] == nil {
            route["auto_detect_interface"] = true
        }
        root["route"] = route
        root["inbounds"] = [tun]
        api["external_controller"] = "127.0.0.1:\(port)"
        api["secret"] = secret
        exp["clash_api"] = api
        root["experimental"] = exp
        return Prepared(
            config: try JSONSerialization.data(
                withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes]),
            probe: probe, final: final, kind: kind, ruleCount: (route["rules"] as? [Object])?.count ?? 0,
            dnsCount: (dns?["servers"] as? [Object])?.count ?? 0, outboundCount: nodes.count,
            insecureTLS: nodes.contains { ($0["tls"] as? Object)?["insecure"] as? Bool == true }, trial: trial
        )
    }
}
