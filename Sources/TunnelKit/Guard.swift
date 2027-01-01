import Darwin
import Foundation

public enum TunnelGuard {
    public static func checkPort(_ port: UInt16, label: String) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TunnelError("无法检查 \(label) 端口。") }
        defer { close(fd) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = port.bigEndian
        let length = socklen_t(addr.sin_len)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        guard bound == 0 else {
            throw TunnelError("\(label)端口 127.0.0.1:\(port) 已被占用。")
        }
    }

    public static func pickFreePort(
        preferred: UInt16 = TunnelProfile.port,
        fallbackRange: ClosedRange<UInt16> = 19092...19192
    ) throws -> UInt16 {
        if (try? checkPort(preferred, label: "本机控制器")) != nil {
            return preferred
        }
        for candidate in fallbackRange where candidate != preferred {
            if (try? checkPort(candidate, label: "本机控制器")) != nil {
                return candidate
            }
        }
        throw TunnelError("本机控制器端口范围 \(fallbackRange.lowerBound)-\(fallbackRange.upperBound) 均被占用。")
    }

    public static func check(mixedPort: UInt16? = nil) throws {
        try checkPort(TunnelProfile.port, label: "本机控制器")
        if let mixedPort {
            try checkPort(mixedPort, label: "本机代理")
        }
    }
}
