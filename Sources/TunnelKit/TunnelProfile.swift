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
    public static let limit = 128 * 1024
    public static let example = Data(
        """
        {
          "outbounds": [{ "type": "direct", "tag": "direct" }],
          "route": { "final": "direct" }
        }
        """.utf8)

    // Only these typed values cross into the generated root configuration.
    // Never merge an untrusted dictionary, config file, path or argument vector.
    private typealias Object = [String: Any]
    private static func fields(
        _ value: Any?, strings: Set<String> = [], flags: Set<String> = [],
        lists: Set<String> = [], children: Set<String> = []
    ) throws -> Object {
        guard let input = value as? Object else { throw TunnelError("需要 JSON 对象。") }
        var result: Object = [:]
        for (key, item) in input {
            if children.contains(key) { continue }
            if strings.contains(key), let s = item as? String, !s.contains("\0") {
                result[key] = s
            } else if flags.contains(key), let n = item as? NSNumber,
                CFGetTypeID(n) == CFBooleanGetTypeID()
            {
                result[key] = n.boolValue
            } else if lists.contains(key), let a = item as? [String] {
                result[key] = a
            } else {
                throw TunnelError("TUN 不支持该字段或值类型：\(key.prefix(60))")
            }
        }
        return result
    }

    private static func outbound(_ input: Object) throws -> Object {
        var node = try fields(
            input,
            strings: [
                "tag", "type", "server", "password", "username", "method",
                "uuid", "flow", "security", "packet_encoding", "version", "network", "default",
                "congestion_control",
            ],
            lists: ["outbounds"], children: ["tls", "server_port", "transport"])
        guard let kind = node["type"] as? String,
            [
                "direct", "selector", "socks", "http", "shadowsocks",
                "trojan", "vless", "vmess", "hysteria2", "tuic",
            ].contains(kind),
            let tag = node["tag"] as? String, !tag.isEmpty
        else { throw TunnelError("不支持的出站类型或缺少 tag。") }
        if let value = input["server_port"] {
            guard let port = value as? UInt16, port > 0,
                CFGetTypeID(value as CFTypeRef) != CFBooleanGetTypeID()
            else { throw TunnelError("server_port 无效。") }
            node["server_port"] = port
        }
        if let tls = input["tls"] as? Object {
            var clean = try fields(
                tls, strings: ["server_name", "min_version", "max_version"],
                flags: ["enabled", "insecure"], lists: ["alpn"], children: ["utls", "reality"])
            if let u = tls["utls"] {
                clean["utls"] = try fields(u, strings: ["fingerprint"], flags: ["enabled"])
            }
            if let r = tls["reality"] {
                clean["reality"] = try fields(r, strings: ["public_key", "short_id"], flags: ["enabled"])
            }
            node["tls"] = clean
        } else if input["tls"] != nil {
            throw TunnelError("tls 必须是对象。")
        }
        if let t = input["transport"] {
            node["transport"] = try fields(t, strings: ["type", "path", "service_name"])
        }
        return node
    }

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

        public var summary: String {
            let mode =
                kind == "direct" ? "默认直连" : kind == "selector" ? "默认使用选择组" : "默认出站 " + kind.uppercased()
            return "\(mode) · \(ruleCount) 条规则"
        }

        // Reuse only the sanitized outbounds and routing policy. Never copy the
        // privileged inbound or its controller into the login-session service.
        public func localTrial() throws -> Data {
            guard var local = try JSONSerialization.jsonObject(with: config) as? Object else {
                throw TunnelError("运行配置无效。")
            }
            local.removeValue(forKey: "experimental")
            // The trial must respect existing system routes, including another VPN.
            if var route = local["route"] as? Object {
                route.removeValue(forKey: "auto_detect_interface")
                local["route"] = route
            }
            local["inbounds"] = [
                ["type": "mixed", "tag": "_singscope_trial", "listen": "127.0.0.1", "listen_port": 17890]
                    as Object
            ]
            if let probe {
                local["outbounds"] = (local["outbounds"] as? [Object])?.filter {
                    $0["tag"] as? String != probe.direct
                }
            }
            return try JSONSerialization.data(withJSONObject: local, options: [.sortedKeys])
        }
    }

    public static func prepare(_ data: Data, secret: String) throws -> Prepared {
        guard data.count <= limit, !secret.isEmpty,
            let root = try JSONSerialization.jsonObject(with: data) as? Object,
            let nodes = root["outbounds"] as? [Object], (1...32).contains(nodes.count),
            let routing = root["route"] as? Object
        else {
            throw TunnelError("tun.json 需要 outbounds 和 route，最大 128 KB。")
        }
        _ = try fields(root, children: ["outbounds", "route", "recovery_url"])
        var outputs = try nodes.map(outbound)
        var route = try fields(routing, strings: ["final"], children: ["rules"])
        guard Set(outputs.compactMap { $0["tag"] as? String }).count == outputs.count else {
            throw TunnelError("出站 tag 必须唯一。")
        }
        guard let final = route["final"] as? String,
            let kind = outputs.first(where: { $0["tag"] as? String == final })?["type"] as? String
        else { throw TunnelError("route.final 必须指向有效的出站。") }
        var probe: Probe?
        if let raw = root["recovery_url"] {
            guard let text = raw as? String, text.utf8.count <= 1024,
                let url = URL(string: text), url.scheme == "https", let host = url.host, !host.isEmpty,
                url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                !final.contains("/"), final != ".", final != ".."
            else {
                throw TunnelError("recovery_url 需要 HTTPS 地址，不能包含凭据、参数或片段。出站名不能含斜线。")
            }
            let direct = "_singscope_direct_probe"
            guard !outputs.contains(where: { $0["tag"] as? String == direct }) else {
                throw TunnelError("出站名与恢复检测保留名称冲突。")
            }
            outputs.append(["type": "direct", "tag": direct])
            probe = Probe(url: url, final: final, direct: direct)
        }
        var rules: [Object] = [["action": "sniff"]]
        if let raw = routing["rules"] {
            guard let list = raw as? [Object], list.count <= 512 else {
                throw TunnelError("rules 需要数组，最多 512 条。")
            }
            for item in list {
                let rule = try fields(
                    item, strings: ["action", "outbound"], flags: ["ip_is_private", "invert"],
                    lists: [
                        "domain", "domain_suffix", "domain_keyword", "ip_cidr", "process_name",
                        "process_path",
                        "network", "protocol",
                    ])
                guard ["route", "reject"].contains(rule["action"] as? String ?? "route") else {
                    throw TunnelError("仅支持 route 与 reject 规则。")
                }
                rules.append(rule)
            }
        }
        route["rules"] = rules
        route["auto_detect_interface"] = true
        route["find_process"] = true
        route["default_domain_resolver"] = "system"
        let tun: Object = [
            "type": "tun", "tag": "tun-in", "address": [address + "/30", address6 + "/126"],
            "mtu": 1400, "auto_route": true, "dns_mode": "disabled",
            "route_address": ["0.0.0.0/1", "128.0.0.0/1", "::/1", "8000::/1"],
        ]
        let config: Object = [
            "log": ["level": "warn"], "inbounds": [tun], "outbounds": outputs, "route": route,
            "dns": ["servers": [["type": "local", "tag": "system"]]],
            "experimental": [
                "clash_api": ["external_controller": "127.0.0.1:\(port)", "secret": secret]
            ],
        ]
        return Prepared(
            config: try JSONSerialization.data(
                withJSONObject: config, options: [.sortedKeys, .withoutEscapingSlashes]),
            probe: probe, final: final, kind: kind, ruleCount: rules.count - 1
        )
    }
}
