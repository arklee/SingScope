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

    public static func render(_ data: Data, secret: String) throws -> Data {
        try prepare(data, secret: secret).config
    }

    public struct Prepared: Sendable {
        public let config: Data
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

    }

    // Only strip the settings we actually replace. All policy fields, including
    // rule_set, are passed to sing-box without a second schema in Swift.
    static func source(_ data: Data) throws -> (Object, [String]) {
        guard data.count <= limit, data.count > 0 else { throw TunnelError("请提供 JSON 对象，最大 8 MB。") }
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data, options: [.json5Allowed]) } catch {
            throw TunnelError(
                (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? "JSON 格式错误。")
        }
        guard var root = object as? Object else {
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
        if route["find_process"] == nil { route["find_process"] = true }
        // Leave route_address unset. sing-tun's Darwin implementation avoids
        // zero-based prefixes so interface-bound sockets can use the real default.
        let tun: Object = [
            "type": "tun", "tag": "tun-in", "address": [address + "/30", address6 + "/126"],
            "mtu": 1400, "auto_route": true, "dns_mode": "disabled",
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
            final: final, kind: kind, ruleCount: (route["rules"] as? [Object])?.count ?? 0,
            dnsCount: (dns?["servers"] as? [Object])?.count ?? 0, outboundCount: nodes.count,
            insecureTLS: nodes.contains { ($0["tls"] as? Object)?["insecure"] as? Bool == true }
        )
    }
}
