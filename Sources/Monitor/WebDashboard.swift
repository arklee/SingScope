import Foundation

public enum WebDashboard: String, CaseIterable, Sendable, Identifiable {
    case zashboard
    case metacubexd
    case yacd
    case local

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .zashboard: "Zashboard"
        case .metacubexd: "Metacubexd"
        case .yacd: "Yacd"
        case .local: "本地 /ui"
        }
    }

    public func url(host: String = "127.0.0.1", port: UInt16, secret: String) -> URL? {
        let encodedHost = host.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? host
        let encodedSecret = secret.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? secret
        switch self {
        case .zashboard:
            return URL(
                string:
                    "https://board.zash.run.place/#/setup?hostname=\(encodedHost)&port=\(port)&secret=\(encodedSecret)&http=1"
            )
        case .metacubexd:
            return URL(
                string:
                    "https://metacubexd.pages.dev/#/setup?http=true&hostname=\(encodedHost)&port=\(port)&secret=\(encodedSecret)"
            )
        case .yacd:
            return URL(
                string:
                    "https://yacd.metacubex.one/?hostname=\(encodedHost)&port=\(port)&secret=\(encodedSecret)"
            )
        case .local:
            return URL(string: "http://\(host):\(port)/ui/")
        }
    }
}
