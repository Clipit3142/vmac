import Foundation

/// `[bind:]hostPort:guestPort`, e.g. `8080:80` (this Mac's 127.0.0.1:8080 reaches the guest's port 80) or
/// `0.0.0.0:8080:80` (also from the LAN). TCP only.
public struct PortForward: Hashable, Sendable, CustomStringConvertible {
    public var bind: IPv4
    public var hostPort: UInt16
    public var guestPort: UInt16

    public init(bind: IPv4 = IPv4(127, 0, 0, 1), hostPort: UInt16, guestPort: UInt16) {
        self.bind = bind; self.hostPort = hostPort; self.guestPort = guestPort
    }

    public static func parse(_ raw: String) throws -> PortForward {
        var s = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if s.hasSuffix("/tcp") { s.removeLast(4) }
        if s.hasSuffix("/udp") { throw VMacError(.usage, "'\(raw)': only TCP ports can be forwarded") }
        let parts = s.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        func port(_ p: String) throws -> UInt16 {
            guard let v = UInt16(p), v > 0 else { throw VMacError(.usage, "'\(raw)': '\(p)' isn't a port (1–65535)") }
            return v
        }
        switch parts.count {
        case 1: let p = try port(parts[0]); return PortForward(hostPort: p, guestPort: p)
        case 2: return PortForward(hostPort: try port(parts[0]), guestPort: try port(parts[1]))
        case 3:
            let b = parts[0] == "localhost" ? "127.0.0.1" : parts[0]
            guard let ip = IPv4(b) else { throw VMacError(.usage, "'\(raw)': '\(parts[0])' isn't an IPv4 address to listen on") }
            return PortForward(bind: ip, hostPort: try port(parts[1]), guestPort: try port(parts[2]))
        default:
            throw VMacError(.usage, "'\(raw)' isn't a port forward; use HOSTPORT:GUESTPORT, e.g. 8080:80")
        }
    }

    /// The canonical spelling stored in vmac.json.
    public var description: String {
        bind == IPv4(127, 0, 0, 1) ? "\(hostPort):\(guestPort)" : "\(bind):\(hostPort):\(guestPort)"
    }
}
