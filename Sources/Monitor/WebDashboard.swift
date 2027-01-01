import Foundation

public enum WebDashboard: String, CaseIterable, Sendable, Identifiable {
    case zashboard
    case metacubexd
    case yacd

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .zashboard: "Zashboard"
        case .metacubexd: "Metacubexd"
        case .yacd: "Yacd"
        }
    }

    public var subtitle: String {
        switch self {
        case .zashboard: "现代简洁，功能全面"
        case .metacubexd: "Clash Meta 生态常用面板"
        case .yacd: "轻量经典面板"
        }
    }

    public var downloadURL: URL {
        switch self {
        case .zashboard:
            URL(string: "https://github.com/Zephyruso/zashboard/releases/latest/download/dist.zip")!
        case .metacubexd:
            URL(string: "https://github.com/MetaCubeX/metacubexd/archive/refs/heads/gh-pages.zip")!
        case .yacd:
            URL(string: "https://github.com/MetaCubeX/Yacd-meta/archive/refs/heads/gh-pages.zip")!
        }
    }

    /// Same-origin local URL served by sing-box at http://127.0.0.1:<port>/ui/.
    public func localURL(port: UInt16, secret: String) -> URL? {
        let encodedSecret = secret.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? secret
        switch self {
        case .zashboard:
            return URL(
                string:
                    "http://127.0.0.1:\(port)/ui/#/setup?hostname=127.0.0.1&port=\(port)&secret=\(encodedSecret)"
            )
        case .metacubexd:
            return URL(
                string:
                    "http://127.0.0.1:\(port)/ui/#/setup?http=true&hostname=127.0.0.1&port=\(port)&secret=\(encodedSecret)"
            )
        case .yacd:
            return URL(
                string:
                    "http://127.0.0.1:\(port)/ui/?hostname=127.0.0.1&port=\(port)&secret=\(encodedSecret)"
            )
        }
    }
}
