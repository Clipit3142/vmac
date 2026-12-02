import Foundation

// Wire formats for the `network: vmac` router (PLAN.md §7): Ethernet, ARP, IPv4, UDP, TCP, ICMP.
// Frames are plain [UInt8]; parsing works on offsets and copies only payloads.

/// An IPv4 address, host byte order.
public struct IPv4: Hashable, Comparable, Sendable, CustomStringConvertible {
    public var raw: UInt32
    public init(_ raw: UInt32) { self.raw = raw }
    public init(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) {
        raw = UInt32(a) << 24 | UInt32(b) << 16 | UInt32(c) << 8 | UInt32(d)
    }
    public init?(_ s: String) {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var v: UInt32 = 0
        for p in parts {
            guard !p.isEmpty, p.count <= 3, p.allSatisfy(\.isNumber), let n = UInt32(p), n <= 255 else { return nil }
            v = v << 8 | n
        }
        raw = v
    }
    init(_ b: [UInt8], _ o: Int) { raw = Bytes.be32(b, o) }

    public var description: String { "\(raw >> 24).\(raw >> 16 & 0xFF).\(raw >> 8 & 0xFF).\(raw & 0xFF)" }
    public static func < (a: IPv4, b: IPv4) -> Bool { a.raw < b.raw }
    public static let zero = IPv4(0)
    public static let broadcast = IPv4(0xFFFF_FFFF)
    public var isMulticast: Bool { raw >> 28 == 0xE }
    var bytes: [UInt8] { [UInt8(raw >> 24), UInt8(raw >> 16 & 0xFF), UInt8(raw >> 8 & 0xFF), UInt8(raw & 0xFF)] }

    /// sockaddr_in for this address and port.
    func sockaddr(port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = raw.bigEndian
        return a
    }
}

public struct MAC: Hashable, Sendable, CustomStringConvertible {
    public var bytes: [UInt8]
    public init(_ bytes: [UInt8]) { self.bytes = bytes }
    public init?(_ s: String) {
        let p = s.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        guard p.count == 6 else { return nil }
        bytes = p
    }
    public static let broadcast = MAC([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    public var description: String { bytes.map { String(format: "%02x", $0) }.joined(separator: ":") }
}

enum Bytes {
    @inline(__always) static func be16(_ b: [UInt8], _ o: Int) -> UInt16 { UInt16(b[o]) << 8 | UInt16(b[o + 1]) }
    @inline(__always) static func be32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) << 24 | UInt32(b[o + 1]) << 16 | UInt32(b[o + 2]) << 8 | UInt32(b[o + 3])
    }
    @inline(__always) static func put16(_ b: inout [UInt8], _ o: Int, _ v: UInt16) { b[o] = UInt8(v >> 8); b[o + 1] = UInt8(v & 0xFF) }
    @inline(__always) static func put32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
        b[o] = UInt8(v >> 24); b[o + 1] = UInt8(v >> 16 & 0xFF); b[o + 2] = UInt8(v >> 8 & 0xFF); b[o + 3] = UInt8(v & 0xFF)
    }

    /// Internet checksum (RFC 1071) over b[range], starting from a partial sum.
    static func checksum(_ b: [UInt8], _ range: Range<Int>, initial: UInt32 = 0) -> UInt16 {
        var sum = initial
        var i = range.lowerBound
        b.withUnsafeBufferPointer { p in
            while i + 1 < range.upperBound { sum &+= UInt32(p[i]) << 8 | UInt32(p[i + 1]); i += 2 }
            if i < range.upperBound { sum &+= UInt32(p[i]) << 8 }
        }
        while sum >> 16 != 0 { sum = (sum & 0xFFFF) &+ (sum >> 16) }
        return ~UInt16(sum)
    }

    /// Partial sum of the TCP/UDP pseudo header.
    static func pseudo(_ src: IPv4, _ dst: IPv4, proto: UInt8, length: Int) -> UInt32 {
        (src.raw >> 16) &+ (src.raw & 0xFFFF) &+ (dst.raw >> 16) &+ (dst.raw & 0xFFFF) &+ UInt32(proto) &+ UInt32(length)
    }
}

enum EtherType { static let ipv4: UInt16 = 0x0800, arp: UInt16 = 0x0806 }
enum IPProto { static let icmp: UInt8 = 1, tcp: UInt8 = 6, udp: UInt8 = 17 }

/// A parsed IPv4 packet inside an Ethernet frame (offsets into `frame`).
struct IPPacket {
    var src: IPv4, dst: IPv4, proto: UInt8
    var srcMAC: MAC
    var frame: [UInt8]
    var payloadStart: Int, payloadEnd: Int
    var payload: [UInt8] { Array(frame[payloadStart..<payloadEnd]) }

    /// Nil for anything that isn't a whole, unfragmented IPv4 packet.
    static func parse(_ f: [UInt8]) -> IPPacket? {
        guard f.count >= 34, Bytes.be16(f, 12) == EtherType.ipv4, f[14] >> 4 == 4 else { return nil }
        let ihl = Int(f[14] & 0x0F) * 4
        let total = Int(Bytes.be16(f, 16))
        guard ihl >= 20, total >= ihl, 14 + total <= f.count else { return nil }
        let frag = Bytes.be16(f, 20)
        guard frag & 0x3FFF == 0 else { return nil }   // MF set or an offset: a fragment
        return IPPacket(src: IPv4(f, 26), dst: IPv4(f, 30), proto: f[23], srcMAC: MAC(Array(f[6..<12])),
                        frame: f, payloadStart: 14 + ihl, payloadEnd: 14 + total)
    }
}

struct ARPPacket {
    var op: UInt16, senderMAC: MAC, senderIP: IPv4, targetIP: IPv4

    static func parse(_ f: [UInt8]) -> ARPPacket? {
        guard f.count >= 42, Bytes.be16(f, 12) == EtherType.arp, Bytes.be16(f, 14) == 1, Bytes.be16(f, 16) == EtherType.ipv4 else { return nil }
        return ARPPacket(op: Bytes.be16(f, 20), senderMAC: MAC(Array(f[22..<28])), senderIP: IPv4(f, 28), targetIP: IPv4(f, 38))
    }
}

struct UDPDatagram {
    var srcPort: UInt16, dstPort: UInt16, payload: [UInt8]
    static func parse(_ p: IPPacket) -> UDPDatagram? {
        let o = p.payloadStart
        guard p.payloadEnd - o >= 8 else { return nil }
        let len = Int(Bytes.be16(p.frame, o + 4))
        guard len >= 8, o + len <= p.payloadEnd else { return nil }
        return UDPDatagram(srcPort: Bytes.be16(p.frame, o), dstPort: Bytes.be16(p.frame, o + 2), payload: Array(p.frame[(o + 8)..<(o + len)]))
    }
}

struct TCPFlags: OptionSet, Hashable {
    let rawValue: UInt8
    static let fin = TCPFlags(rawValue: 0x01), syn = TCPFlags(rawValue: 0x02), rst = TCPFlags(rawValue: 0x04)
    static let psh = TCPFlags(rawValue: 0x08), ack = TCPFlags(rawValue: 0x10)
}

struct TCPSegment {
    var srcPort: UInt16, dstPort: UInt16
    var seq: UInt32, ack: UInt32
    var flags: TCPFlags
    var window: UInt16
    var mss: UInt16?
    var windowScale: UInt8?
    var payload: [UInt8] = []

    static func parse(_ p: IPPacket) -> TCPSegment? {
        let f = p.frame, o = p.payloadStart
        guard p.payloadEnd - o >= 20 else { return nil }
        let off = Int(f[o + 12] >> 4) * 4
        guard off >= 20, o + off <= p.payloadEnd else { return nil }
        var s = TCPSegment(srcPort: Bytes.be16(f, o), dstPort: Bytes.be16(f, o + 2), seq: Bytes.be32(f, o + 4), ack: Bytes.be32(f, o + 8),
                           flags: TCPFlags(rawValue: f[o + 13] & 0x1F), window: Bytes.be16(f, o + 14))
        var i = o + 20
        while i < o + off {
            let kind = f[i]
            if kind == 0 { break }
            if kind == 1 { i += 1; continue }
            guard i + 1 < o + off else { break }
            let len = Int(f[i + 1])
            guard len >= 2, i + len <= o + off else { break }
            if kind == 2, len == 4 { s.mss = Bytes.be16(f, i + 2) }
            if kind == 3, len == 3 { s.windowScale = min(14, f[i + 2]) }
            i += len
        }
        s.payload = Array(f[(o + off)..<p.payloadEnd])
        return s
    }

    /// Sequence space the segment uses (SYN and FIN count as one each).
    var length: UInt32 { UInt32(payload.count) + (flags.contains(.syn) ? 1 : 0) + (flags.contains(.fin) ? 1 : 0) }
}

/// Sequence-number arithmetic modulo 2^32.
enum Seq {
    @inline(__always) static func lt(_ a: UInt32, _ b: UInt32) -> Bool { Int32(bitPattern: a &- b) < 0 }
    @inline(__always) static func le(_ a: UInt32, _ b: UInt32) -> Bool { Int32(bitPattern: a &- b) <= 0 }
}

/// Builders. Frames we send never carry options beyond MSS and window scale on SYNs.
enum Frame {
    static func ethernet(dst: MAC, src: MAC, type: UInt16, payload: [UInt8]) -> [UInt8] {
        var f = [UInt8](); f.reserveCapacity(14 + payload.count)
        f += dst.bytes; f += src.bytes; f += [UInt8(type >> 8), UInt8(type & 0xFF)]
        f += payload
        return f
    }

    static func arpReply(srcMAC: MAC, srcIP: IPv4, dstMAC: MAC, dstIP: IPv4) -> [UInt8] {
        var a = [UInt8](repeating: 0, count: 28)
        Bytes.put16(&a, 0, 1); Bytes.put16(&a, 2, EtherType.ipv4); a[4] = 6; a[5] = 4; Bytes.put16(&a, 6, 2)
        a.replaceSubrange(8..<14, with: srcMAC.bytes); Bytes.put32(&a, 14, srcIP.raw)
        a.replaceSubrange(18..<24, with: dstMAC.bytes); Bytes.put32(&a, 24, dstIP.raw)
        return ethernet(dst: dstMAC, src: srcMAC, type: EtherType.arp, payload: a)
    }

    /// One IPv4 header + payload; `fragment` gives the flags/offset word (DF by default).
    static func ipv4Header(src: IPv4, dst: IPv4, proto: UInt8, payloadLength: Int, id: UInt16, fragment: UInt16 = 0x4000) -> [UInt8] {
        var h = [UInt8](repeating: 0, count: 20)
        h[0] = 0x45
        Bytes.put16(&h, 2, UInt16(20 + payloadLength))
        Bytes.put16(&h, 4, id)
        Bytes.put16(&h, 6, fragment)
        h[8] = 64; h[9] = proto
        Bytes.put32(&h, 12, src.raw); Bytes.put32(&h, 16, dst.raw)
        Bytes.put16(&h, 10, Bytes.checksum(h, 0..<20))
        return h
    }

    /// IPv4 frames for a transport payload, fragmented to fit `mtu` when needed (UDP only gets that big).
    static func ip(dstMAC: MAC, srcMAC: MAC, src: IPv4, dst: IPv4, proto: UInt8, transport: [UInt8], id: UInt16, mtu: Int = 1500) -> [[UInt8]] {
        if 20 + transport.count <= mtu {
            var f = [UInt8](); f.reserveCapacity(34 + transport.count)
            f += dstMAC.bytes; f += srcMAC.bytes; f += [0x08, 0x00]
            f += ipv4Header(src: src, dst: dst, proto: proto, payloadLength: transport.count, id: id)
            f += transport
            return [f]
        }
        let chunk = (mtu - 20) & ~7
        var frames: [[UInt8]] = []
        var off = 0
        while off < transport.count {
            let end = min(transport.count, off + chunk)
            let more: UInt16 = end < transport.count ? 0x2000 : 0
            let piece = Array(transport[off..<end])
            frames.append(ethernet(dst: dstMAC, src: srcMAC, type: EtherType.ipv4,
                                   payload: ipv4Header(src: src, dst: dst, proto: proto, payloadLength: piece.count, id: id,
                                                       fragment: more | UInt16(off / 8)) + piece))
            off = end
        }
        return frames
    }

    static func udp(src: IPv4, srcPort: UInt16, dst: IPv4, dstPort: UInt16, payload: [UInt8]) -> [UInt8] {
        var u = [UInt8](repeating: 0, count: 8)
        Bytes.put16(&u, 0, srcPort); Bytes.put16(&u, 2, dstPort); Bytes.put16(&u, 4, UInt16(8 + payload.count))
        u += payload
        var c = Bytes.checksum(u, 0..<u.count, initial: Bytes.pseudo(src, dst, proto: IPProto.udp, length: u.count))
        if c == 0 { c = 0xFFFF }
        Bytes.put16(&u, 6, c)
        return u
    }

    static func tcp(src: IPv4, dst: IPv4, srcPort: UInt16, dstPort: UInt16, seq: UInt32, ack: UInt32, flags: TCPFlags,
                    window: UInt16, mss: UInt16? = nil, windowScale: UInt8? = nil, payload: ArraySlice<UInt8> = []) -> [UInt8] {
        var opts: [UInt8] = []
        if let m = mss { opts += [2, 4, UInt8(m >> 8), UInt8(m & 0xFF)] }
        if let w = windowScale { opts += [1, 3, 3, w] }
        let hl = 20 + opts.count
        var t = [UInt8](repeating: 0, count: hl)
        t.reserveCapacity(hl + payload.count)
        Bytes.put16(&t, 0, srcPort); Bytes.put16(&t, 2, dstPort)
        Bytes.put32(&t, 4, seq); Bytes.put32(&t, 8, ack)
        t[12] = UInt8(hl / 4) << 4
        t[13] = flags.rawValue
        Bytes.put16(&t, 14, window)
        t.replaceSubrange(20..<hl, with: opts)
        t += payload
        Bytes.put16(&t, 16, Bytes.checksum(t, 0..<t.count, initial: Bytes.pseudo(src, dst, proto: IPProto.tcp, length: t.count)))
        return t
    }

    /// ICMP echo reply/request: type 0 or 8.
    static func icmpEcho(type: UInt8, id: UInt16, seq: UInt16, data: [UInt8]) -> [UInt8] {
        var m = [UInt8](repeating: 0, count: 8)
        m[0] = type
        Bytes.put16(&m, 4, id); Bytes.put16(&m, 6, seq)
        m += data
        Bytes.put16(&m, 2, Bytes.checksum(m, 0..<m.count))
        return m
    }
}
