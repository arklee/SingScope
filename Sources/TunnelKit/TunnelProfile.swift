import Foundation
import Network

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
            } else if lists.contains(key), let s = item as? String {
                result[key] = [s]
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
        if let value = input["server_port"] { node["server_port"] = try portNumber(value) }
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

    private static func portNumber(_ value: Any) throws -> UInt16 {
        guard let port = value as? UInt16, port > 0, CFGetTypeID(value as CFTypeRef) != CFBooleanGetTypeID()
        else { throw TunnelError("端口必须为 1–65535 的整数。") }
        return port
    }

    // DNS runs in the privileged core. Permit network resolvers only, never
    // hosts files, certificate paths, remote providers or arbitrary headers.
    private static func dnsOptions(_ raw: Any?, route: inout Object) throws -> Object {
        let defaults: Object = ["servers": [["type": "local", "tag": "system"]]]
        let input = raw ?? defaults
        var dns = try fields(
            input, strings: ["final", "strategy"], flags: ["disable_cache", "disable_expire"],
            children: ["servers", "rules"])
        guard let values = input as? Object, let servers = values["servers"] as? [Object],
            (1...16).contains(servers.count)
        else { throw TunnelError("dns.servers 需要 1–16 个服务器。") }
        var tags = Set<String>()
        var clean: [Object] = []
        for server in servers {
            guard let tag = server["tag"] as? String, !tag.isEmpty, tags.insert(tag).inserted,
                let kind = server["type"] as? String, ["local", "udp", "tcp", "tls", "https"].contains(kind)
            else { throw TunnelError("DNS 需要唯一 tag，类型限 local、udp、tcp、tls 或 https。") }
            var item = try fields(
                server, strings: ["type", "tag", "server", "path", "detour"],
                children: ["server_port", "tls"])
            if kind != "local" {
                guard let host = server["server"] as? String,
                    IPv4Address(host) != nil || IPv6Address(host) != nil
                else { throw TunnelError("远程 DNS 的 server 请填写 IP，证书域名填入 tls.server_name。") }
            }
            if let port = server["server_port"] { item["server_port"] = try portNumber(port) }
            if let tls = server["tls"] {
                item["tls"] = try fields(tls, strings: ["server_name"], flags: ["enabled"])
            }
            clean.append(item)
        }
        dns["servers"] = clean
        let fallback =
            (route["default_domain_resolver"] as? String) ?? (dns["final"] as? String)
            ?? (clean[0]["tag"] as? String ?? "")
        guard let resolver = clean.first(where: { $0["tag"] as? String == fallback }),
            resolver["detour"] == nil,
            tags.contains(dns["final"] as? String ?? fallback)
        else {
            throw TunnelError("请检查 dns.final，并让 route.default_domain_resolver 指向不含 detour 的 DNS，避免解析节点时循环。")
        }
        route["default_domain_resolver"] = fallback
        if let rules = values["rules"] {
            guard let list = rules as? [Object], list.count <= 512 else {
                throw TunnelError("dns.rules 最多 512 条。")
            }
            dns["rules"] = try list.map { entry in
                let rule = try fields(
                    entry, strings: ["action", "server"], flags: ["invert"],
                    lists: ["domain", "domain_suffix", "domain_keyword", "query_type", "process_name"])
                let action = rule["action"] as? String ?? "route"
                guard
                    action == "reject"
                        || (action == "route" && tags.contains(rule["server"] as? String ?? ""))
                else { throw TunnelError("DNS 规则须指定已有 server 或使用 reject。") }
                return rule
            }
        }
        return dns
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
        public let dnsCount: Int
        public let outboundCount: Int
        public let insecureTLS: Bool

        public var summary: String {
            let mode =
                kind == "direct" ? "默认直连" : kind == "selector" ? "默认使用选择组" : "默认出站 " + kind.uppercased()
            return "\(mode) · \(outboundCount) 个出站 · \(ruleCount) 条路由规则 · \(dnsCount) 个 DNS"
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
            let routing = (root["route"] ?? Object()) as? Object
        else {
            throw TunnelError("请提供包含 1–32 个 outbounds 的 JSON，最大 128 KB。")
        }
        _ = try fields(root, children: ["outbounds", "route", "recovery_url", "dns", "log"])
        var outputs = try nodes.map(outbound)
        var route = try fields(
            routing, strings: ["final", "default_domain_resolver"], flags: ["find_process"],
            children: ["rules"])
        let dns = try dnsOptions(root["dns"], route: &route)
        let log = try fields(
            root["log"] ?? ["level": "warn"], strings: ["level"], flags: ["disabled", "timestamp"])
        if route["final"] == nil && outputs.count == 1 { route["final"] = outputs[0]["tag"] }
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
        var rules: [Object] = []
        if let raw = routing["rules"] {
            guard let list = raw as? [Object], list.count <= 512 else {
                throw TunnelError("rules 需要数组，最多 512 条。")
            }
            for item in list {
                var rule = try fields(
                    item, strings: ["action", "outbound"], flags: ["ip_is_private", "invert"],
                    lists: [
                        "domain", "domain_suffix", "domain_keyword", "ip_cidr", "process_name",
                        "process_path",
                        "network", "protocol", "port_range",
                    ], children: ["port"])
                if let value = item["port"] {
                    rule["port"] = try ((value as? [Any]) ?? [value]).map(portNumber)
                }
                let action = rule["action"] as? String ?? "route"
                switch action {
                case "route":
                    guard let tag = rule["outbound"] as? String,
                        nodes.contains(where: { $0["tag"] as? String == tag })
                    else { throw TunnelError("路由规则的 outbound 必须指向已有出站。") }
                case "sniff", "reject": break
                case "hijack-dns":
                    guard rule["invert"] as? Bool != true,
                        rule["protocol"] as? [String] == ["dns"] || rule["port"] as? [UInt16] == [53]
                    else { throw TunnelError("hijack-dns 需要限定 protocol 为 dns 或 port 为 53。") }
                default: throw TunnelError("路由动作仅支持 route、reject、sniff 和限定范围的 hijack-dns。")
                }
                rules.append(rule)
            }
        }
        let ruleCount = rules.count
        if !rules.contains(where: { $0["action"] as? String == "sniff" }) {
            rules.insert(["action": "sniff"], at: 0)
        }
        route["rules"] = rules
        route["auto_detect_interface"] = true
        route["find_process"] = route["find_process"] ?? true
        let tun: Object = [
            "type": "tun", "tag": "tun-in", "address": [address + "/30", address6 + "/126"],
            "mtu": 1400, "auto_route": true, "dns_mode": "disabled",
            "route_address": ["0.0.0.0/1", "128.0.0.0/1", "::/1", "8000::/1"],
        ]
        let config: Object = [
            "log": log, "inbounds": [tun], "outbounds": outputs, "route": route,
            "dns": dns,
            "experimental": [
                "clash_api": ["external_controller": "127.0.0.1:\(port)", "secret": secret]
            ],
        ]
        return Prepared(
            config: try JSONSerialization.data(
                withJSONObject: config, options: [.sortedKeys, .withoutEscapingSlashes]),
            probe: probe, final: final, kind: kind, ruleCount: ruleCount,
            dnsCount: (dns["servers"] as? [Object])?.count ?? 0, outboundCount: nodes.count,
            insecureTLS: nodes.contains { ($0["tls"] as? Object)?["insecure"] as? Bool == true }
        )
    }
}
