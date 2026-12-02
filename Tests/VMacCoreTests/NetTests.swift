import Foundation
import Testing
@testable import VMacCore

/// `network: vmac` (PLAN.md §7): wire formats, DHCP/DNS, rule precedence, and the router end to end with a
/// fake guest on the other side of the socket pair.
@Suite struct NetPacketTests {
    @Test func tcpRoundTripWithOptionsAndChecksum() throws {
        let src = IPv4(10, 233, 233, 1), dst = IPv4(10, 233, 233, 2)
        let t = Frame.tcp(src: src, dst: dst, srcPort: 443, dstPort: 50_000, seq: 7, ack: 9, flags: [.syn, .ack], window: 1000,
                          mss: 1460, windowScale: 3, payload: [1, 2, 3][...])
        // The checksum over the segment plus pseudo header comes out as zero.
        #expect(Bytes.checksum(t, 0..<t.count, initial: Bytes.pseudo(src, dst, proto: IPProto.tcp, length: t.count)) == 0)
        let f = try #require(Frame.ip(dstMAC: .broadcast, srcMAC: NetRouter.mac, src: src, dst: dst, proto: IPProto.tcp, transport: t, id: 1).first)
        let p = try #require(IPPacket.parse(f))
        #expect(p.src == src && p.dst == dst && Bytes.checksum(f, 14..<34) == 0)
        let s = try #require(TCPSegment.parse(p))
        #expect(s.srcPort == 443 && s.seq == 7 && s.ack == 9 && s.flags == [.syn, .ack] && s.mss == 1460 && s.windowScale == 3 && s.payload == [1, 2, 3])
        #expect(s.length == 4)
    }

    @Test func bigUDPIsFragmented() {
        let u = Frame.udp(src: NetRouter.gateway, srcPort: 53, dst: NetRouter.guestIP, dstPort: 5353, payload: [UInt8](repeating: 7, count: 3000))
        let frames = Frame.ip(dstMAC: .broadcast, srcMAC: NetRouter.mac, src: NetRouter.gateway, dst: NetRouter.guestIP, proto: IPProto.udp, transport: u, id: 9)
        #expect(frames.count == 3 && frames.allSatisfy { $0.count <= 1514 })
        #expect(Bytes.be16(frames[0], 20) == 0x2000 && Bytes.be16(frames[1], 20) == 0x2000 | 185 && Bytes.be16(frames[2], 20) == 370)
        #expect(IPPacket.parse(frames[0]) == nil)   // fragments aren't taken as whole packets
    }

    @Test func sequenceArithmeticWraps() {
        #expect(Seq.lt(0xFFFF_FFF0, 5) && !Seq.lt(5, 0xFFFF_FFF0) && Seq.le(5, 5))
    }

    @Test func ipv4Parsing() {
        #expect(IPv4("192.168.1.20")?.description == "192.168.1.20")
        #expect(IPv4("256.1.1.1") == nil && IPv4("1.2.3") == nil && IPv4("a.b.c.d") == nil)
    }
}

@Suite struct DHCPDNSTests {
    static func discover(type: UInt8, requested: IPv4? = nil) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 240)
        b[0] = 1; b[1] = 1; b[2] = 6
        Bytes.put32(&b, 4, 0xDEAD_BEEF)
        b.replaceSubrange(28..<34, with: [0x52, 0x54, 0, 1, 2, 3])
        b.replaceSubrange(236..<240, with: [99, 130, 83, 99])
        b += [53, 1, type]
        if let r = requested { b += [50, 4] + r.bytes }
        b.append(255)
        return b
    }

    @Test func offersAndAcksTheOneAddress() throws {
        let m = try #require(DHCP.parse(Self.discover(type: DHCP.discover)))
        #expect(m.xid == 0xDEAD_BEEF && m.chaddr.description == "52:54:00:01:02:03")
        let (t, offer) = try #require(DHCP.reply(to: m, guest: NetRouter.guestIP, server: NetRouter.gateway, mask: NetRouter.netmask, dns: NetRouter.gateway))
        #expect(t == DHCP.offer && IPv4(offer, 16) == NetRouter.guestIP && offer.count >= 300)
        let req = try #require(DHCP.parse(Self.discover(type: DHCP.request, requested: NetRouter.guestIP)))
        #expect(DHCP.reply(to: req, guest: NetRouter.guestIP, server: NetRouter.gateway, mask: NetRouter.netmask, dns: NetRouter.gateway)?.type == DHCP.ack)
        let other = try #require(DHCP.parse(Self.discover(type: DHCP.request, requested: IPv4(192, 168, 64, 5))))
        #expect(DHCP.reply(to: other, guest: NetRouter.guestIP, server: NetRouter.gateway, mask: NetRouter.netmask, dns: NetRouter.gateway)?.type == DHCP.nak)
    }

    static func query(_ name: String, type: UInt16 = DNS.typeA) -> [UInt8] {
        [0x12, 0x34, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0] + DNS.encodeName(name) + [UInt8(type >> 8), UInt8(type & 0xFF), 0, 1]
    }

    @Test func questionsAndAnswers() throws {
        let q = Self.query("WWW.GitHub.com")
        let question = try #require(DNS.question(q))
        #expect(question.name == "www.github.com" && question.type == DNS.typeA && question.id == 0x1234)
        // A response with a compressed CNAME chain: www.github.com → github.com → 140.82.112.3.
        var r = DNS.response(to: q, question: question, rcode: DNS.noError)
        Bytes.put16(&r, 6, 2)
        r += [0xC0, 0x0C, 0, 5, 0, 1, 0, 0, 0, 60, 0, 2, 0xC0, 0x10]      // CNAME → the "github.com" inside the question
        r += [0xC0, 0x10, 0, 1, 0, 1, 0, 0, 1, 0, 0, 4, 140, 82, 112, 3]
        let a = DNS.answers(r)
        #expect(a.count == 2 && a[0].target == "github.com" && a[1].name == "github.com" && a[1].address == IPv4(140, 82, 112, 3) && a[1].ttl == 256)
        let nx = DNS.response(to: q, question: question, rcode: DNS.nxDomain)
        #expect(DNS.rcode(nx) == DNS.nxDomain && nx[2] & 0x80 != 0 && DNS.answers(nx).isEmpty)
        let host = DNS.response(to: q, question: question, rcode: DNS.noError, addresses: [NetRouter.hostAlias])
        #expect(DNS.answers(host).first?.address == NetRouter.hostAlias)
    }

    @Test func nameserversFromResolvConf() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("resolv-\(UUID()).conf")
        try "# comment\nsearch lan\nnameserver 192.168.1.1\nnameserver fe80::1%en0\nnameserver 1.1.1.1\n".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(DNS.systemNameservers(url.path) == [IPv4(192, 168, 1, 1), IPv4(1, 1, 1, 1)])
    }
}

@Suite struct NetPolicyTests {
    static let me = IPv4(192, 168, 1, 10)
    func policy(allow: [String] = [], block: [String] = []) -> NetPolicy {
        NetPolicy(allow: allow, block: block, hostAddresses: [Self.me, NetRouter.hostAlias])
    }

    @Test func defaultsAllowTheInternetOnly() {
        let p = policy()
        #expect(p.decide(IPv4(8, 8, 8, 8)) == .init(allow: true, reason: "internet"))
        #expect(p.decide(IPv4(192, 168, 1, 1)) == .init(allow: false, reason: "lan"))
        #expect(p.decide(IPv4(10, 0, 0, 1)).allow == false && p.decide(IPv4(172, 20, 0, 1)).allow == false)
        #expect(p.decide(IPv4(169, 254, 1, 1)).allow == false && p.decide(IPv4(100, 100, 100, 100)).allow == false)
        #expect(p.decide(Self.me) == .init(allow: false, reason: "host"))
        #expect(p.decide(NetRouter.hostAlias).reason == "host")
        #expect(p.decide(IPv4(127, 0, 0, 1)).allow == false && p.decide(IPv4(224, 0, 0, 251)).allow == false)
        #expect(!p.isAllowList)
    }

    @Test func keywordsAndLongestPrefix() {
        let lan = policy(allow: ["lan"])
        #expect(lan.decide(IPv4(192, 168, 1, 1)).allow && !lan.decide(Self.me).allow)   // the host stays blocked
        #expect(policy(allow: ["host"]).decide(Self.me).allow && policy(allow: ["host"]).decide(NetRouter.hostAlias).allow)
        let p = policy(allow: ["192.168.1.20", "1.2.3.0/24"], block: ["1.2.0.0/16"])
        #expect(p.decide(IPv4(192, 168, 1, 20)).allow && !p.decide(IPv4(192, 168, 1, 21)).allow)
        #expect(p.decide(IPv4(1, 2, 3, 4)).allow && !p.decide(IPv4(1, 2, 4, 4)).allow)
        // A rule for exactly a built-in range replaces it; a target in both lists is blocked.
        #expect(policy(allow: ["192.168.0.0/16"]).decide(IPv4(192, 168, 5, 5)).allow)
        #expect(!policy(allow: ["9.9.9.9"], block: ["9.9.9.9"]).decide(IPv4(9, 9, 9, 9)).allow)
    }

    @Test func namesBeatAddressesButNeverOpenTheLAN() {
        let p = policy(allow: ["github.com"], block: ["internet"])
        #expect(p.isAllowList)
        let gh = IPv4(140, 82, 112, 3)
        #expect(p.decide(gh, names: ["api.github.com"]) == .init(allow: true, reason: "rule: allow github.com"))
        #expect(!p.decide(gh).allow)                                                // no name known: internet is blocked
        #expect(!p.decide(gh, names: ["notgithub.com"]).allow)                      // suffix match is by label
        #expect(!p.decide(IPv4(192, 168, 1, 5), names: ["evil.github.com"]).allow)  // DNS can't open the LAN
        #expect(policy(allow: ["lan", "x.com"]).decide(IPv4(192, 168, 1, 5), names: ["x.com"]).allow)
        let b = policy(allow: ["example.com"], block: ["ads.example.com"])
        #expect(!b.decide(gh, names: ["ads.example.com"]).allow && b.decide(gh, names: ["www.example.com"]).allow)
        #expect(!b.decide(gh, names: ["www.example.com", "ads.example.com"]).allow)  // the more specific name wins
        let tie = policy(allow: ["a.com"], block: ["b.com"])
        #expect(!tie.decide(gh, names: ["a.com", "b.com"]).allow)                   // equal depth: block wins
        #expect(b.decideName("ads.example.com")?.allow == false && b.decideName("other.org") == nil)
    }

    @Test func ruleSyntax() throws {
        #expect(try NetPolicy.normalize("*.GitHub.com.") == "github.com")
        #expect(try NetPolicy.normalize("10.1.2.3/8") == "10.0.0.0/8")
        #expect(try NetPolicy.normalize("1.2.3.4/32") == "1.2.3.4")
        #expect(try NetPolicy.normalize("LAN") == "lan")
        for bad in ["1.2.3.4/33", "", "foo bar", "1.2.3.4/x", "a..b", "123"] {
            #expect(throws: VMacError.self) { try NetPolicy.normalize(bad) }
        }
    }

    @Test func portForwards() throws {
        #expect(try PortForward.parse("8080:80") == PortForward(hostPort: 8080, guestPort: 80))
        #expect(try PortForward.parse("2222").guestPort == 2222)
        #expect(try PortForward.parse("0.0.0.0:2222:22").description == "0.0.0.0:2222:22")
        #expect(try PortForward.parse("localhost:5000:5000/tcp").description == "5000:5000")
        for bad in ["8080:80/udp", "0:80", "x:1", "1:2:3:4", "99999:1"] {
            #expect(throws: VMacError.self) { try PortForward.parse(bad) }
        }
    }

    @Test func configRoundTripAndValidation() throws {
        var c = VMConfig(name: "n")
        #expect(c.network.mode == .vmac && c.network.log)
        c.network.allow = ["github.com"]; c.network.forward = ["8080:80"]
        let back = try JSONDecoder().decode(VMConfig.self, from: JSONEncoder().encode(c))
        #expect(back.network == c.network)
        // Existing VMs keep the mode their file names; the new fields default to empty.
        let old = try JSONDecoder().decode(NetworkSpec.self, from: Data(#"{"mode":"nat","mac":"52:54:00:00:00:01"}"#.utf8))
        #expect(old.mode == .nat && old.allow.isEmpty && old.log)
        var bad = c
        bad.network.allow = ["not a rule"]; bad.network.forward = ["8080:80", "8080:81"]
        let check = ConfigRules.validate(bad, against: c, caps: ConfigRulesTests.caps)
        #expect(check.errors.count == 2)
    }
}

/// A TCP flow driven by hand: segments in, segments out, a socket pair standing in for the real peer.
@Suite struct TCPFlowTests {
    final class Owner: TCPFlowOwner {
        var out: [TCPSegment] = []
        var reading = false, writing = false
        var closed: Bool?
        var canSend = true
        var now = 0.0
        func emit(_ flow: TCPFlow, seq: UInt32, ack: UInt32, flags: TCPFlags, window: UInt16, mss: UInt16?, windowScale: UInt8?, payload: ArraySlice<UInt8>) {
            out.append(TCPSegment(srcPort: flow.remotePort, dstPort: flow.guestPort, seq: seq, ack: ack, flags: flags, window: window, mss: mss,
                                  windowScale: windowScale, payload: Array(payload)))
        }
        func setReading(_ flow: TCPFlow, _ on: Bool) { reading = on }
        func setWriting(_ flow: TCPFlow, _ on: Bool) { writing = on }
        func flowClosed(_ flow: TCPFlow, reset: Bool) { closed = reset }
    }

    static func pair() -> (Int32, Int32) {
        var fds: [Int32] = [0, 0]
        socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
        for fd in fds { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
        return (fds[0], fds[1])
    }

    static func seg(_ flags: TCPFlags, seq: UInt32, ack: UInt32 = 0, window: UInt16 = 65_535, payload: [UInt8] = [], ws: UInt8? = nil) -> TCPSegment {
        TCPSegment(srcPort: 50_000, dstPort: 443, seq: seq, ack: ack, flags: flags, window: window, mss: flags.contains(.syn) ? 1460 : nil,
                   windowScale: ws, payload: payload)
    }

    static func readAll(_ fd: Int32) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 65_536)
        let n = read(fd, &b, b.count)
        return n > 0 ? Array(b[0..<n]) : []
    }

    @Test func guestConnectionRelaysBothWaysAndCloses() throws {
        let o = Owner()
        let (mine, peer) = Self.pair()
        defer { close(mine); close(peer) }
        let f = TCPFlow(syn: Self.seg([.syn], seq: 1000, ws: 6), guestPort: 50_000, remoteIP: IPv4(1, 1, 1, 1), remotePort: 443, fd: mine, owner: o)
        f.connected()
        let synAck = try #require(o.out.last)
        #expect(synAck.flags == [.syn, .ack] && synAck.ack == 1001 && synAck.mss == 1460 && synAck.windowScale == 3)
        let iss = synAck.seq
        // Handshake completes with data on the ACK.
        f.segment(Self.seg([.ack, .psh], seq: 1001, ack: iss &+ 1, window: 1000, payload: Array("hello".utf8)))
        #expect(f.state == .established && o.reading)
        #expect(Self.readAll(peer) == Array("hello".utf8))
        #expect(o.out.last?.ack == 1006 && o.out.last?.flags == [.ack])
        // The peer answers: 3000 bytes go out as MSS-sized segments within the guest's window (1000 << 6).
        let reply = [UInt8](repeating: 0x41, count: 3000)
        _ = write(peer, reply, reply.count)
        o.out.removeAll()
        f.hostReadable()
        #expect(o.out.map(\.payload.count) == [1460, 1460, 80] && o.out[0].seq == iss &+ 1)
        // A lost segment: nothing acked, the timer goes back to the first unacked byte.
        o.out.removeAll()
        o.now = 1
        f.tick()
        #expect(o.out.first?.seq == iss &+ 1 && o.out.count == 3)
        f.segment(Self.seg([.ack], seq: 1006, ack: iss &+ 3001, window: 1000))
        #expect(f.sendBuf.isEmpty && f.deadline == nil)
        // Peer closes: FIN to the guest; guest acks it and closes too; the flow ends without a reset.
        shutdown(peer, SHUT_WR)
        o.out.removeAll()
        f.hostReadable()
        #expect(o.out.last?.flags == [.fin, .ack] && o.out.last?.seq == iss &+ 3001)
        f.segment(Self.seg([.ack, .fin], seq: 1006, ack: iss &+ 3002))
        #expect(o.closed == false && f.state == .closed)
    }

    @Test func outOfOrderDataIsDroppedAndReacked() {
        let o = Owner()
        let (mine, peer) = Self.pair()
        defer { close(mine); close(peer) }
        let f = TCPFlow(syn: Self.seg([.syn], seq: 1, ws: nil), guestPort: 50_000, remoteIP: IPv4(1, 1, 1, 1), remotePort: 443, fd: mine, owner: o)
        f.connected()
        let iss = o.out.last!.seq
        f.segment(Self.seg([.ack], seq: 2, ack: iss &+ 1))
        f.segment(Self.seg([.ack], seq: 7, ack: iss &+ 1, payload: [6, 7]))   // a gap before it
        #expect(o.out.last?.ack == 2 && Self.readAll(peer).isEmpty)
        f.segment(Self.seg([.ack], seq: 2, ack: iss &+ 1, payload: [1, 2, 3, 4, 5]))
        f.segment(Self.seg([.ack], seq: 4, ack: iss &+ 1, payload: [3, 4, 5, 6, 7]))   // overlaps what we have
        #expect(Self.readAll(peer) == [1, 2, 3, 4, 5, 6, 7] && o.out.last?.ack == 9)
    }

    @Test func guestResetAndRefusedConnect() {
        let o = Owner()
        let (mine, peer) = Self.pair()
        defer { close(peer) }
        let f = TCPFlow(syn: Self.seg([.syn], seq: 1), guestPort: 50_000, remoteIP: IPv4(1, 1, 1, 1), remotePort: 443, fd: mine, owner: o)
        f.connectFailed()
        #expect(o.out.last?.flags == [.rst, .ack] && o.out.last?.ack == 2 && o.closed == false)
        let o2 = Owner()
        let g = TCPFlow(syn: Self.seg([.syn], seq: 1), guestPort: 50_000, remoteIP: IPv4(1, 1, 1, 1), remotePort: 443, fd: mine, owner: o2)
        g.connected()
        g.segment(Self.seg([.ack], seq: 2, ack: o2.out.last!.seq &+ 1))
        g.segment(Self.seg([.rst], seq: 2))
        #expect(o2.closed == true)
        close(mine)
    }

    @Test func forwardOpensTowardTheGuest() throws {
        let o = Owner()
        let (mine, peer) = Self.pair()
        defer { close(mine); close(peer) }
        let f = TCPFlow(forwardTo: 80, from: NetRouter.gateway, port: 49_152, fd: mine, owner: o)
        let syn = try #require(o.out.last)
        #expect(syn.flags == [.syn] && syn.dstPort == 80 && syn.windowScale == 3)
        f.segment(TCPSegment(srcPort: 80, dstPort: 49_152, seq: 500, ack: syn.seq &+ 1, flags: [.syn, .ack], window: 2000, mss: 1400, windowScale: nil))
        #expect(f.state == .established && f.mss == 1400 && f.rcvShift == 0 && o.out.last?.flags == [.ack] && o.out.last?.ack == 501)
    }
}

/// The router with a fake guest: DHCP, ARP, a TCP connection through to a local server, blocks, a forward.
@Suite(.serialized) struct NetRouterTests {
    final class Guest {
        let fd: Int32
        static let mac = MAC([0x52, 0x54, 0, 0xAA, 0xBB, 0xCC])
        init(_ r: NetRouter) { fd = r.guestSideFD }

        func send(_ frames: [[UInt8]]) { for f in frames { _ = f.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) } } }
        func sendTCP(to dst: IPv4, port: UInt16, from sport: UInt16, seq: UInt32, ack: UInt32 = 0, flags: TCPFlags, payload: [UInt8] = []) {
            let t = Frame.tcp(src: NetRouter.guestIP, dst: dst, srcPort: sport, dstPort: port, seq: seq, ack: ack, flags: flags, window: 65_535,
                              mss: flags.contains(.syn) ? 1460 : nil, payload: payload[...])
            send(Frame.ip(dstMAC: NetRouter.mac, srcMAC: Self.mac, src: NetRouter.guestIP, dst: dst, proto: IPProto.tcp, transport: t, id: 1))
        }

        /// The next frame matching `want`, within `seconds`.
        func next(_ seconds: Double = 3, _ want: ([UInt8]) -> Bool) -> [UInt8]? {
            let end = Date().addingTimeInterval(seconds)
            var buf = [UInt8](repeating: 0, count: 65_536)
            while Date() < end {
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&p, 1, 100) > 0 else { continue }
                let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
                if n > 0, want(Array(buf[0..<n])) { return Array(buf[0..<n]) }
            }
            return nil
        }

        func nextTCP(_ seconds: Double = 3, _ want: (TCPSegment) -> Bool) -> TCPSegment? {
            next(seconds) { f in IPPacket.parse(f).flatMap(TCPSegment.parse).map(want) ?? false }
                .flatMap { IPPacket.parse($0).flatMap(TCPSegment.parse) }
        }
    }

    static func bundle() throws -> VMBundle {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vn-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".vmac"), withIntermediateDirectories: true)
        return VMBundle(root: root)
    }

    /// A one-shot local TCP server: returns its port; accepts, reads a line, writes `reply`.
    static func server(reply: String) -> (UInt16, Int32) {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        var a = IPv4(127, 0, 0, 1).sockaddr(port: 0)
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        listen(s, 4)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &len) } }
        let port = UInt16(bigEndian: a.sin_port)
        Thread.detachNewThread {
            let c = accept(s, nil, nil)
            guard c >= 0 else { return }
            var b = [UInt8](repeating: 0, count: 100)
            _ = read(c, &b, b.count)
            _ = reply.withCString { write(c, $0, strlen($0)) }
            close(c)
        }
        return (port, s)
    }

    @Test func dhcpArpAndAConnectionToTheHost() throws {
        let b = try Self.bundle()
        defer { try? FileManager.default.removeItem(at: b.root) }
        var spec = NetworkSpec()
        spec.allow = ["host"]
        let r = try NetRouter(bundle: b, spec: spec)
        #expect(r.start().isEmpty)
        defer { r.stop() }
        let g = Guest(r)

        // DHCP: a discover gets an offer for the guest address.
        let disc = Frame.udp(src: .zero, srcPort: 68, dst: .broadcast, dstPort: 67, payload: DHCPDNSTests.discover(type: DHCP.discover))
        g.send(Frame.ip(dstMAC: .broadcast, srcMAC: Guest.mac, src: .zero, dst: .broadcast, proto: IPProto.udp, transport: disc, id: 1))
        let offer = try #require(g.next { IPPacket.parse($0).flatMap(UDPDatagram.parse)?.dstPort == 68 })
        let d = try #require(IPPacket.parse(offer).flatMap(UDPDatagram.parse))
        #expect(IPv4(d.payload, 16) == NetRouter.guestIP)

        // ARP for the gateway.
        var arp = [UInt8](repeating: 0, count: 28)
        Bytes.put16(&arp, 0, 1); Bytes.put16(&arp, 2, EtherType.ipv4); arp[4] = 6; arp[5] = 4; Bytes.put16(&arp, 6, 1)
        arp.replaceSubrange(8..<14, with: Guest.mac.bytes); Bytes.put32(&arp, 14, NetRouter.guestIP.raw); Bytes.put32(&arp, 24, NetRouter.gateway.raw)
        g.send([Frame.ethernet(dst: .broadcast, src: Guest.mac, type: EtherType.arp, payload: arp)])
        let reply = try #require(g.next { ARPPacket.parse($0)?.op == 2 })
        #expect(ARPPacket.parse(reply)?.senderMAC == NetRouter.mac && ARPPacket.parse(reply)?.senderIP == NetRouter.gateway)

        // TCP to host.vmac.internal reaches this Mac's 127.0.0.1.
        let (port, s) = Self.server(reply: "world")
        defer { close(s) }
        g.sendTCP(to: NetRouter.hostAlias, port: port, from: 40_000, seq: 100, flags: [.syn])
        let synAck = try #require(g.nextTCP { $0.flags == [.syn, .ack] })
        #expect(synAck.ack == 101)
        g.sendTCP(to: NetRouter.hostAlias, port: port, from: 40_000, seq: 101, ack: synAck.seq &+ 1, flags: [.ack, .psh], payload: Array("hello\n".utf8))
        let data = try #require(g.nextTCP { !$0.payload.isEmpty })
        #expect(data.payload == Array("world".utf8))
        let fin = try #require(g.nextTCP { $0.flags.contains(.fin) })
        g.sendTCP(to: NetRouter.hostAlias, port: port, from: 40_000, seq: 107, ack: fin.seq &+ 1, flags: [.ack, .fin])
        #expect(g.nextTCP(1) { $0.flags.contains(.ack) && $0.ack == 108 } != nil)
        #expect(r.status().stats.tcpOpened == 1)
    }

    @Test func blockedDestinationsGetAReset() throws {
        let b = try Self.bundle()
        defer { try? FileManager.default.removeItem(at: b.root) }
        let r = try NetRouter(bundle: b, spec: NetworkSpec())
        r.start()
        defer { r.stop() }
        let g = Guest(r)
        for dst in [NetRouter.hostAlias, IPv4(192, 168, 1, 1), IPv4(10, 0, 0, 1), NetRouter.gateway] {
            g.sendTCP(to: dst, port: 80, from: 40_001, seq: 5, flags: [.syn])
            let rst = try #require(g.nextTCP { $0.flags.contains(.rst) })
            #expect(rst.ack == 6)
        }
        #expect(r.status().stats.blocked == 4)
        let log = try String(contentsOf: b.dotDir.appendingPathComponent("net.log"), encoding: .utf8)
        #expect(log.contains("block   tcp 192.168.1.1:80: lan") && log.contains("block   tcp host.vmac.internal:80: host"))
    }

    @Test func forwardReachesTheGuestAndRulesApplyLive() throws {
        let b = try Self.bundle()
        defer { try? FileManager.default.removeItem(at: b.root) }
        let r = try NetRouter(bundle: b, spec: NetworkSpec())
        r.start()
        defer { r.stop() }
        let g = Guest(r)
        // Find a free port, then forward it to the guest's port 80.
        let probe = socket(AF_INET, SOCK_STREAM, 0)
        var a = IPv4(127, 0, 0, 1).sockaddr(port: 0)
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(probe, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(probe, $0, &len) } }
        let port = UInt16(bigEndian: a.sin_port)
        close(probe)
        var spec = NetworkSpec()
        spec.forward = ["\(port):80"]
        #expect(r.apply(spec).isEmpty && r.status().forwards == ["\(port):80"])

        let c = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(c) }
        var to = IPv4(127, 0, 0, 1).sockaddr(port: port)
        let rc = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(c, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        #expect(rc == 0)
        let syn = try #require(g.nextTCP { $0.flags == [.syn] && $0.dstPort == 80 })
        let t = Frame.tcp(src: NetRouter.guestIP, dst: NetRouter.gateway, srcPort: 80, dstPort: syn.srcPort, seq: 9000, ack: syn.seq &+ 1,
                          flags: [.syn, .ack], window: 65_535, mss: 1460)
        g.send(Frame.ip(dstMAC: NetRouter.mac, srcMAC: Guest.mac, src: NetRouter.guestIP, dst: NetRouter.gateway, proto: IPProto.tcp, transport: t, id: 2))
        #expect(g.nextTCP { $0.flags == [.ack] && $0.ack == 9001 } != nil)
        _ = "GET /".withCString { write(c, $0, 5) }
        let data = try #require(g.nextTCP { !$0.payload.isEmpty })
        #expect(data.payload == Array("GET /".utf8))

        // Removing the forward stops the listener.
        #expect(r.apply(NetworkSpec()).isEmpty && r.status().forwards.isEmpty)
    }
}
