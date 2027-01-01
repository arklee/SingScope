import Foundation

public struct TunnelError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum TunnelProfile {
    public static let port: UInt16 = 19092
    public static let defaultMixedPort: UInt16 = 7890
    public static let address = "172.29.255.1"
    public static let address6 = "fd8a:7c31:6d25::1"
    public static let tunDNS = "172.29.255.2"
    public static let limit = 8 * 1024 * 1024
    public static let example = Data(
        """
        {
          "outbounds": [{ "type": "direct", "tag": "direct" }],
          "route": { "final": "direct" }
        }
        """.utf8)

    public struct RuntimeOptions: Sendable, Equatable {
        public var tunEnabled: Bool
        public var mixedPort: UInt16
        public var controllerPort: UInt16
        public var secret: String
        public var localDNSFallback: String?
        public var externalUIPath: String?

        public init(
            tunEnabled: Bool,
            mixedPort: UInt16 = TunnelProfile.defaultMixedPort,
            controllerPort: UInt16 = TunnelProfile.port,
            secret: String,
            localDNSFallback: String? = nil,
            externalUIPath: String? = nil
        ) {
            self.tunEnabled = tunEnabled
            self.mixedPort = mixedPort
            self.controllerPort = controllerPort
            self.secret = secret
            self.localDNSFallback = localDNSFallback
            self.externalUIPath = externalUIPath
        }
    }

    public struct Prepared: Sendable {
        public let config: Data
        public let mixedPort: UInt16
        public let controllerPort: UInt16
        public let tunEnabled: Bool
        public let hasDNS: Bool
        public let usesPhysicalDNS: Bool
        public let hasExternalUI: Bool
    }

    typealias Object = [String: Any]

    public static func prepare(_ data: Data, options: RuntimeOptions) throws -> Prepared {
        guard data.count <= limit, !data.isEmpty else {
            throw TunnelError("请提供有效的 JSON 配置对象，最大 8 MB。")
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [.json5Allowed])
        } catch {
            throw TunnelError(
                (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? "JSON 格式错误。")
        }
        guard var root = object as? Object else {
            throw TunnelError("配置顶层必须是 JSON 对象。")
        }
        guard !options.secret.isEmpty else {
            throw TunnelError("内部控制器密钥不能为空。")
        }

        // Preserve non-TUN user inbounds; filter out TUN entries so the UI switch owns TUN state.
        let existingInbounds = root["inbounds"] as? [Object] ?? []
        var inbounds = existingInbounds.filter { ($0["type"] as? String)?.lowercased() != "tun" }

        var effectiveMixedPort = options.mixedPort
        if let local = inbounds.first(where: { item in
            let type = (item["type"] as? String)?.lowercased()
            let listen = (item["listen"] as? String) ?? ""
            let port = portValue(item["listen_port"])
            return (type == "mixed" || type == "http")
                && (listen == "127.0.0.1" || listen == "::1")
                && port != nil
        }), let foundPort = portValue(local["listen_port"]) {
            effectiveMixedPort = foundPort
        } else {
            let mixed: Object = [
                "type": "mixed",
                "tag": "mixed-in",
                "listen": "127.0.0.1",
                "listen_port": Int(options.mixedPort),
            ]
            inbounds.append(mixed)
        }

        if options.tunEnabled {
            // Omit route_address so sing-tun uses Darwin's split ranges that preserve physical egress.
            let tun: Object = [
                "type": "tun",
                "tag": "tun-in",
                "address": [address + "/30", address6 + "/126"],
                "mtu": 1400,
                "auto_route": true,
            ]
            inbounds.append(tun)
        }
        root["inbounds"] = inbounds

        var route = root["route"] as? Object ?? Object()
        if route["find_process"] == nil {
            route["find_process"] = true
        }
        if options.tunEnabled && route["auto_detect_interface"] == nil
            && route["default_interface"] == nil
        {
            route["auto_detect_interface"] = true
        }

        // When TUN takes over macOS system DNS (pointing it at 172.29.255.2), rewrite any
        // `type: "local"` DNS server in-memory to direct UDP against the real physical DNS
        // so queries do not loop back through mDNSResponder into the TUN interface.
        var hasDNS = false
        var usesPhysicalDNS = false
        if var dns = root["dns"] as? Object, var servers = dns["servers"] as? [Object], !servers.isEmpty {
            hasDNS = true
            if options.tunEnabled, let fallback = options.localDNSFallback, !fallback.isEmpty {
                servers = servers.map { server in
                    guard (server["type"] as? String)?.lowercased() == "local" else { return server }
                    usesPhysicalDNS = true
                    var rewritten: Object = ["type": "udp", "server": fallback]
                    if let tag = server["tag"] { rewritten["tag"] = tag }
                    if let detour = server["detour"] { rewritten["detour"] = detour }
                    return rewritten
                }
                dns["servers"] = servers
                root["dns"] = dns

                var rules = route["rules"] as? [Object] ?? []
                let hasHijack = rules.contains { ($0["action"] as? String) == "hijack-dns" }
                if !hasHijack {
                    rules.insert(
                        ["network": ["udp", "tcp"], "port": 53, "action": "hijack-dns"],
                        at: 0)
                    route["rules"] = rules
                }
            }
        }
        root["route"] = route

        var exp = root["experimental"] as? Object ?? Object()
        var api = exp["clash_api"] as? Object ?? Object()
        let userExternalUI = (api["external_ui"] as? String)?.isEmpty == false
        if !userExternalUI, let path = options.externalUIPath, !path.isEmpty {
            api["external_ui"] = path
        }
        let hasExternalUI = (api["external_ui"] as? String)?.isEmpty == false
        api["external_controller"] = "127.0.0.1:\(options.controllerPort)"
        api["secret"] = options.secret
        exp["clash_api"] = api
        root["experimental"] = exp

        let rendered = try JSONSerialization.data(
            withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])
        return Prepared(
            config: rendered,
            mixedPort: effectiveMixedPort,
            controllerPort: options.controllerPort,
            tunEnabled: options.tunEnabled,
            hasDNS: hasDNS,
            usesPhysicalDNS: usesPhysicalDNS,
            hasExternalUI: hasExternalUI)
    }

    private static func portValue(_ raw: Any?) -> UInt16? {
        if let n = raw as? Int, n > 0, n <= Int(UInt16.max) { return UInt16(n) }
        if let n = raw as? NSNumber, n.intValue > 0, n.intValue <= Int(UInt16.max) {
            return UInt16(n.intValue)
        }
        return nil
    }
}
