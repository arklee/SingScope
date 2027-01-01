import Foundation
import Monitor

struct ServiceError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

public struct LocalProfile: Sendable {
    public let controller: Controller
    public let ports: [UInt16]
    let data: Data
    public let isTrial: Bool

    public static func example(port: UInt16 = 17890) -> Data {
        Data(
            """
            {
              "log": { "level": "warn" },
              "inbounds": [
                { "type": "mixed", "tag": "local", "listen": "127.0.0.1", "listen_port": \(port) }
              ],
              "outbounds": [{ "type": "direct", "tag": "direct" }],
              "route": { "final": "direct", "find_process": true }
            }
            """.utf8)
    }

    // Only the private runtime snapshot gets a session credential.
    init(_ source: Data, apiPort: UInt16, existing: Bool = false, managedTrial: Bool = false) throws {
        typealias Object = [String: Any]
        guard var root = try JSONSerialization.jsonObject(with: source) as? Object,
            let inputs = root["inbounds"] as? [Object], !inputs.isEmpty
        else {
            throw ServiceError("请提供包含 inbounds 的标准 JSON 配置。")
        }
        // Go can match field names case-insensitively. Reject ambiguous spellings
        // of keys that control the scope of the service before re-encoding.
        func requireCanonical(_ object: Object, _ names: Set<String>) throws {
            if let key = object.keys.first(where: { names.contains($0.lowercased()) && !names.contains($0) }) {
                throw ServiceError("配置字段请使用小写：" + key)
            }
        }
        try requireCanonical(root, ["inbounds", "services", "endpoints", "experimental"])
        isTrial = inputs.count == 1 && inputs[0]["tag"] as? String == "_singscope_trial"
        let native = managedTrial || (existing && isTrial)
        guard native || (root["services"] == nil && root["endpoints"] == nil) else {
            throw ServiceError("独立内核暂不支持 services 和 endpoints。")
        }
        var listeners: [UInt16] = []
        for input in inputs {
            try requireCanonical(input, ["type", "listen", "listen_port", "set_system_proxy"])
            guard let kind = input["type"] as? String, ["mixed", "socks", "http"].contains(kind),
                input["listen"] as? String == "127.0.0.1",
                let port = input["listen_port"] as? UInt16, port > 0,
                input["set_system_proxy"] == nil || input["set_system_proxy"] as? Bool == false
            else {
                throw ServiceError("本机模式仅支持 127.0.0.1 的 mixed、socks 或 http 入站。请勿启用 TUN 或系统代理。")
            }
            listeners.append(port)
        }
        guard root["experimental"] == nil || root["experimental"] is Object else {
            throw ServiceError("experimental 必须是 JSON 对象。")
        }
        var experimental = root["experimental"] as? Object ?? [:]
        try requireCanonical(experimental, ["debug", "v2ray_api", "clash_api"])
        guard native || (experimental["debug"] == nil && experimental["v2ray_api"] == nil),
            experimental["clash_api"] == nil || experimental["clash_api"] is Object
        else {
            throw ServiceError("本机模式仅开放 Clash API 控制接口。")
        }
        var api = experimental["clash_api"] as? Object ?? [:]
        try requireCanonical(api, ["external_controller", "secret"])
        let address = api["external_controller"] as? String ?? "127.0.0.1:\(apiPort)"
        let parts = address.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "127.0.0.1", let port = UInt16(parts[1]),
            port > 0, !listeners.contains(port), Set(listeners).count == listeners.count
        else {
            throw ServiceError("控制器必须监听 127.0.0.1，且各端口不能重复。")
        }
        let secret: String
        if existing {
            guard let saved = api["secret"] as? String, !saved.isEmpty else {
                throw ServiceError("运行配置缺少密钥。")
            }
            secret = saved
        } else {
            secret = UUID().uuidString + UUID().uuidString
        }
        api["external_controller"] = address
        api["secret"] = secret
        experimental["clash_api"] = api
        root["experimental"] = experimental
        data = try JSONSerialization.data(
            withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])
        controller = Controller(port: port, secret: secret)
        ports = listeners
    }
}
