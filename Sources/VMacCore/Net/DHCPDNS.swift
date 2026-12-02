import Foundation

/// The router's DHCP server: one guest, one fixed address.
enum DHCP {
    static let discover: UInt8 = 1, offer: UInt8 = 2, request: UInt8 = 3, decline: UInt8 = 4
    static let ack: UInt8 = 5, nak: UInt8 = 6, release: UInt8 = 7, inform: UInt8 = 8

    struct Message {
        var xid: UInt32
        var flags: UInt16
        var ciaddr: IPv4
        var chaddr: MAC
        var type: UInt8
        var requested: IPv4?
        var serverID: IPv4?
    }

    static func parse(_ b: [UInt8]) -> Message? {
        guard b.count >= 240, b[0] == 1, b[1] == 1, b[2] == 6, Array(b[236..<240]) == [99, 130, 83, 99] else { return nil }
        var m = Message(xid: Bytes.be32(b, 4), flags: Bytes.be16(b, 10), ciaddr: IPv4(b, 12), chaddr: MAC(Array(b[28..<34])), type: 0)
        var i = 240
        while i < b.count {
            let code = b[i]
            if code == 255 { break }
            if code == 0 { i += 1; continue }
            guard i + 1 < b.count else { break }
            let len = Int(b[i + 1])
            guard i + 2 + len <= b.count else { break }
            let v = Array(b[(i + 2)..<(i + 2 + len)])
            switch code {
            case 53 where len == 1: m.type = v[0]
            case 50 where len == 4: m.requested = IPv4(v, 0)
            case 54 where len == 4: m.serverID = IPv4(v, 0)
            default: break
            }
            i += 2 + len
        }
        return m.type == 0 ? nil : m
    }

    /// The reply to a client message, or nil when none is due.
    static func reply(to m: Message, guest: IPv4, server: IPv4, mask: IPv4, dns: IPv4, lease: UInt32 = 86_400) -> (type: UInt8, bytes: [UInt8])? {
        let type: UInt8
        switch m.type {
        case discover: type = offer
        case request:
            if let s = m.serverID, s != server { return nil }   // the client picked another server
            let want = m.requested ?? m.ciaddr
            type = (want == guest || want == .zero) ? ack : nak
        case inform: type = ack
        default: return nil
        }
        var b = [UInt8](repeating: 0, count: 240)
        b[0] = 2; b[1] = 1; b[2] = 6
        Bytes.put32(&b, 4, m.xid)
        Bytes.put16(&b, 10, m.flags)
        Bytes.put32(&b, 12, m.ciaddr.raw)
        if type != nak && m.type != inform { Bytes.put32(&b, 16, guest.raw) }
        Bytes.put32(&b, 20, server.raw)
        b.replaceSubrange(28..<34, with: m.chaddr.bytes)
        b.replaceSubrange(236..<240, with: [99, 130, 83, 99])
        func opt(_ code: UInt8, _ v: [UInt8]) { b += [code, UInt8(v.count)] + v }
        func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
        opt(53, [type])
        opt(54, server.bytes)
        if type != nak {
            if m.type != inform { opt(51, be32(lease)); opt(58, be32(lease / 2)); opt(59, be32(lease / 8 * 7)) }
            opt(1, mask.bytes)
            opt(3, server.bytes)
            opt(6, dns.bytes)
            opt(15, Array("vmac.internal".utf8))
        }
        b.append(255)
        if b.count < 300 { b += [UInt8](repeating: 0, count: 300 - b.count) }
        return (type, b)
    }
}

/// Just enough DNS to apply name rules and learn which addresses belong to which names.
enum DNS {
    static let typeA: UInt16 = 1, typeCNAME: UInt16 = 5, typeAAAA: UInt16 = 28, typeHTTPS: UInt16 = 65
    static let noError: UInt8 = 0, servFail: UInt8 = 2, nxDomain: UInt8 = 3, refused: UInt8 = 5

    struct Question { var id: UInt16, name: String, type: UInt16, end: Int }

    struct Record { var name: String, type: UInt16, ttl: UInt32, address: IPv4?, target: String? }

    /// Reads a (possibly compressed) name; returns it lowercased without the trailing dot, and the offset after it.
    static func readName(_ b: [UInt8], _ start: Int) -> (String, Int)? {
        var labels: [String] = []
        var i = start, end = -1, jumps = 0
        while true {
            guard i < b.count else { return nil }
            let len = Int(b[i])
            if len == 0 { i += 1; break }
            if len & 0xC0 == 0xC0 {
                guard i + 1 < b.count, jumps < 16 else { return nil }
                if end < 0 { end = i + 2 }
                i = (len & 0x3F) << 8 | Int(b[i + 1])
                jumps += 1
                continue
            }
            guard len <= 63, i + 1 + len <= b.count else { return nil }
            labels.append(String(decoding: b[(i + 1)..<(i + 1 + len)], as: UTF8.self).lowercased())
            i += 1 + len
            guard labels.count <= 127 else { return nil }
        }
        return (labels.joined(separator: "."), end < 0 ? i : end)
    }

    static func encodeName(_ name: String) -> [UInt8] {
        var out: [UInt8] = []
        for l in name.split(separator: ".") { let u = Array(l.utf8.prefix(63)); out.append(UInt8(u.count)); out += u }
        out.append(0)
        return out
    }

    /// The first question of a standard query.
    static func question(_ b: [UInt8]) -> Question? {
        guard b.count >= 12, b[2] & 0x80 == 0, Bytes.be16(b, 4) >= 1, let (name, i) = readName(b, 12), i + 4 <= b.count else { return nil }
        return Question(id: Bytes.be16(b, 0), name: name, type: Bytes.be16(b, i), end: i + 4)
    }

    static func rcode(_ b: [UInt8]) -> UInt8 { b.count >= 4 ? b[3] & 0x0F : servFail }

    /// The answer records of a response (A and CNAME are decoded; others only named).
    static func answers(_ b: [UInt8]) -> [Record] {
        guard b.count >= 12 else { return [] }
        let qd = Int(Bytes.be16(b, 4)), an = Int(Bytes.be16(b, 6))
        var i = 12
        for _ in 0..<qd {
            guard let (_, e) = readName(b, i), e + 4 <= b.count else { return [] }
            i = e + 4
        }
        var out: [Record] = []
        for _ in 0..<an {
            guard let (name, e) = readName(b, i), e + 10 <= b.count else { break }
            let type = Bytes.be16(b, e), ttl = Bytes.be32(b, e + 4), len = Int(Bytes.be16(b, e + 8))
            let data = e + 10
            guard data + len <= b.count else { break }
            var r = Record(name: name, type: type, ttl: ttl, address: nil, target: nil)
            if type == typeA, len == 4 { r.address = IPv4(b, data) }
            if type == typeCNAME { r.target = readName(b, data)?.0 }
            out.append(r)
            i = data + len
        }
        return out
    }

    /// A response to `query` carrying its question, the given rcode and A answers (no other sections).
    static func response(to query: [UInt8], question q: Question, rcode: UInt8, addresses: [IPv4] = [], ttl: UInt32 = 60) -> [UInt8] {
        var b = Array(query[0..<q.end])
        b[2] = 0x80 | (query[2] & 0x01)   // QR, keep RD
        b[3] = 0x80 | rcode               // RA
        Bytes.put16(&b, 4, 1)
        Bytes.put16(&b, 6, UInt16(addresses.count))
        Bytes.put16(&b, 8, 0); Bytes.put16(&b, 10, 0)
        for a in addresses {
            b += [0xC0, 0x0C, 0, 1, 0, 1]
            b += [UInt8(ttl >> 24), UInt8(ttl >> 16 & 0xFF), UInt8(ttl >> 8 & 0xFF), UInt8(ttl & 0xFF), 0, 4]
            b += a.bytes
        }
        return b
    }

    static func typeName(_ t: UInt16) -> String {
        switch t { case 1: "A"; case 5: "CNAME"; case 12: "PTR"; case 15: "MX"; case 16: "TXT"; case 28: "AAAA"; case 33: "SRV"; case 65: "HTTPS"; default: "type\(t)" }
    }

    /// Nameservers from /etc/resolv.conf (macOS keeps it in step with the primary network service).
    static func systemNameservers(_ path: String = "/etc/resolv.conf") -> [IPv4] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            let f = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            return f.count >= 2 && f[0] == "nameserver" ? IPv4(String(f[1])) : nil
        }
    }
}
