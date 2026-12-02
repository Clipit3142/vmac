import Foundation
import Virtualization

/// `network: vmac` (PLAN.md §7): a small router in the VM's host process. The guest's virtio NIC is a
/// datagram socket pair (`VZFileHandleNetworkDeviceAttachment`); this end answers ARP and DHCP, forwards
/// DNS, and relays TCP, UDP and ping through ordinary host sockets after checking each destination
/// against the rules (NetPolicy). No root, no entitlement; the traffic is this process's, so host firewalls
/// apply. Port forwards (and vmac's own SSH socket) open connections to the guest the other way.
///
/// Everything runs on one serial queue.
public final class NetRouter: @unchecked Sendable, TCPFlowOwner {
    public static let gateway = IPv4(10, 233, 233, 1)
    public static let guestIP = IPv4(10, 233, 233, 2)
    public static let hostAlias = IPv4(10, 233, 233, 254)
    public static let netmask = IPv4(255, 255, 255, 0)
    public static let hostAliasName = "host.vmac.internal"
    static let subnetBroadcast = IPv4(10, 233, 233, 255)
    static let mac = MAC([0x02, 0x76, 0x6D, 0x61, 0x63, 0x01])
    static let loopback = IPv4(127, 0, 0, 1)

    public let attachment: VZFileHandleNetworkDeviceAttachment
    let queue = DispatchQueue(label: "vmac.net", qos: .userInitiated)
    let bundle: VMBundle
    private let vmFD: Int32
    private let vmHandle: FileHandle
    private var vmSource: DispatchSourceRead?
    private var clock: DispatchSourceTimer?
    private var started = false

    private var spec: NetworkSpec
    private var policy: NetPolicy
    private var hostAddresses: [IPv4] = []
    private var names = NameCache()
    private var guestMAC: MAC?
    private var leased = false
    private var ipID: UInt16 = 1

    private struct FlowKey: Hashable { var guestPort: UInt16, remote: IPv4, remotePort: UInt16 }
    private var tcp: [FlowKey: TCPFlow] = [:]
    private var flowIO: [ObjectIdentifier: FlowIO] = [:]
    private var connectDeadline: [ObjectIdentifier: Double] = [:]
    private var udp: [UInt16: UDPFlow] = [:]
    private var listeners: [String: Listener] = [:]   // by forward description, plus "ssh"
    private var nextEphemeral: UInt16 = 49_152

    private var dnsFD: Int32 = -1
    private var dnsSource: DispatchSourceRead?
    private var dnsPending: [UInt16: DNSPending] = [:]
    private var dnsNextID = UInt16.random(in: 0...UInt16.max)
    private var nameservers: [IPv4] = []
    private var nameserversRead = 0.0

    private var icmpFD: Int32 = -1
    private var icmpSource: DispatchSourceRead?
    private var pings: [PingKey: Double] = [:]

    private var outQueue: [[UInt8]] = []
    private var outHead = 0
    private var drainScheduled = false

    private let netLog: NetLog
    private var lastHostScan = 0.0
    private var stats = Stats()

    public struct Stats: Codable, Sendable {
        public var tcpOpened = 0, udpFlows = 0, blocked = 0, dnsQueries = 0, bytesUp = 0, bytesDown = 0
        public var activeTCP = 0, activeUDP = 0
    }

    /// Where vmac's own SSH (and features built on it) reaches the guest's port 22.
    public static func sshSocketPath(for bundle: VMBundle) -> String {
        let p = bundle.dotDir.appendingPathComponent("ssh.sock").path
        if p.utf8.count <= 100 { return p }
        let name = (try? bundle.loadConfig().uuid.uuidString.prefix(12)).map(String.init) ?? "unknown"
        return "/tmp/vmac-\(getuid())/\(name)-ssh.sock"
    }

    public init(bundle: VMBundle, spec: NetworkSpec) throws {
        self.bundle = bundle
        self.spec = spec
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds) == 0 else {
            throw VMacError(.io, "socketpair(): \(String(cString: strerror(errno)))")
        }
        for fd in fds {
            var snd: Int32 = 1 << 20, rcv: Int32 = 4 << 20
            setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &snd, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcv, socklen_t(MemoryLayout<Int32>.size))
        }
        vmFD = fds[0]
        _ = fcntl(vmFD, F_SETFL, fcntl(vmFD, F_GETFL) | O_NONBLOCK)
        vmHandle = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: vmHandle)
        netLog = NetLog(url: bundle.dotDir.appendingPathComponent("net.log"), enabled: spec.log)
        hostAddresses = Self.scanHostAddresses()
        policy = NetPolicy(allow: spec.allow, block: spec.block, hostAddresses: hostAddresses + [Self.hostAlias])
    }

    deinit { close(vmFD) }

    /// The guest's end of the socket pair (tests play the guest on it).
    var guestSideFD: Int32 { vmHandle.fileDescriptor }

    // MARK: lifecycle

    /// Starts relaying. Returns problems that didn't stop it (a forward whose port is taken).
    @discardableResult
    public func start() -> [String] {
        queue.sync {
            guard !started else { return [] }
            started = true
            let s = DispatchSource.makeReadSource(fileDescriptor: vmFD, queue: queue)
            s.setEventHandler { [unowned self] in readFrames() }
            s.resume()
            vmSource = s
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(10))
            t.setEventHandler { [unowned self] in tick() }
            t.resume()
            clock = t
            openHelperSockets()
            var problems: [String] = []
            let ssh = Self.sshSocketPath(for: bundle)
            do { listeners["ssh"] = try Listener(unixPath: ssh, guestPort: 22, router: self) } catch {
                problems.append("vmac's SSH socket: \(error)")
            }
            problems += syncForwards()
            netLog.write("start", "router up: guest \(Self.guestIP), gateway and DNS \(Self.gateway)\(policy.isAllowList ? ", allow-list mode" : "")")
            return problems
        }
    }

    public func stop() {
        queue.sync {
            guard started else { return }
            started = false
            for f in Array(tcp.values) { f.abort() }
            for (_, u) in udp { u.close() }
            udp.removeAll()
            for (_, l) in listeners { l.close() }
            listeners.removeAll()
            vmSource?.cancel(); clock?.cancel()
            dnsSource?.cancel(); icmpSource?.cancel()
            if dnsFD >= 0 { close(dnsFD); dnsFD = -1 }
            if icmpFD >= 0 { close(icmpFD); icmpFD = -1 }
            netLog.write("stop", "router down")
        }
    }

    /// Applies changed rules, forwards or logging to the running router. Connections the new rules block
    /// are reset. Returns problems (a forward whose port is taken).
    public func apply(_ new: NetworkSpec) -> [String] {
        queue.sync {
            spec = new
            netLog.enabled = new.log
            policy = NetPolicy(allow: new.allow, block: new.block, hostAddresses: hostAddresses + [Self.hostAlias])
            var cut = 0
            for f in Array(tcp.values) where !f.inbound && f.state != .closed {
                let v = policy.decide(f.remoteIP, names: names.names(f.remoteIP))
                if !v.allow { netLog.write("block", "tcp \(f.label): reset, the rules changed (\(v.reason))"); f.abort(); cut += 1 }
            }
            for (_, u) in udp { u.peers = u.peers.filter { policy.decide($0, names: names.names($0)).allow } }
            netLog.write("rules", "allow [\(new.allow.joined(separator: ", "))] block [\(new.block.joined(separator: ", "))] forward [\(new.forward.joined(separator: ", "))]\(cut > 0 ? "; reset \(cut) connection(s)" : "")")
            return started ? syncForwards() : []
        }
    }

    public struct Status: Codable, Sendable {
        public var guestIP: String
        public var gateway: String
        public var leased: Bool
        public var allowList: Bool
        public var forwards: [String]
        public var nameservers: [String]
        public var stats: Stats
    }

    public func status() -> Status {
        queue.sync {
            var s = stats
            s.activeTCP = tcp.count; s.activeUDP = udp.count
            return Status(guestIP: Self.guestIP.description, gateway: Self.gateway.description, leased: leased, allowList: policy.isAllowList,
                          forwards: listeners.keys.filter { $0 != "ssh" }.sorted(), nameservers: nameservers.map(\.description), stats: s)
        }
    }

    // MARK: frames from the guest

    private func readFrames() {
        var buf = [UInt8](repeating: 0, count: 65_536)
        for _ in 0..<256 {
            let n = buf.withUnsafeMutableBytes { recv(vmFD, $0.baseAddress, $0.count, 0) }
            guard n > 0 else { return }
            handle(Array(buf[0..<n]))
        }
    }

    private func handle(_ f: [UInt8]) {
        guard f.count >= 14 else { return }
        let type = Bytes.be16(f, 12)
        if type == EtherType.arp, let a = ARPPacket.parse(f) {
            if guestMAC == nil || a.senderIP == Self.guestIP { guestMAC = a.senderMAC }
            if a.op == 1, a.targetIP == Self.gateway || a.targetIP == Self.hostAlias {
                sendFrame(Frame.arpReply(srcMAC: Self.mac, srcIP: a.targetIP, dstMAC: a.senderMAC, dstIP: a.senderIP))
            }
            return
        }
        guard type == EtherType.ipv4, let p = IPPacket.parse(f) else { return }   // IPv6 isn't offered
        if p.src == Self.guestIP || guestMAC == nil { guestMAC = p.srcMAC }
        switch p.proto {
        case IPProto.udp:
            guard let d = UDPDatagram.parse(p) else { return }
            if d.dstPort == 67 { dhcp(d, from: p.srcMAC); return }
            guard p.src == Self.guestIP else { return }
            if p.dst == Self.gateway && d.dstPort == 53 { dnsQuery(d); return }
            udpOut(p, d)
        case IPProto.tcp:
            guard p.src == Self.guestIP, let s = TCPSegment.parse(p) else { return }
            tcpIn(p, s)
        case IPProto.icmp:
            guard p.src == Self.guestIP else { return }
            icmpOut(p)
        default:
            return
        }
    }

    // MARK: sending to the guest

    private func nextID() -> UInt16 { ipID &+= 1; return ipID }

    private func sendIP(src: IPv4, proto: UInt8, transport: [UInt8]) {
        for f in Frame.ip(dstMAC: guestMAC ?? .broadcast, srcMAC: Self.mac, src: src, dst: Self.guestIP, proto: proto, transport: transport, id: nextID()) {
            sendFrame(f)
        }
    }

    private func sendUDP(from src: IPv4, port: UInt16, to guestPort: UInt16, _ payload: [UInt8]) {
        sendIP(src: src, proto: IPProto.udp, transport: Frame.udp(src: src, srcPort: port, dst: Self.guestIP, dstPort: guestPort, payload: payload))
    }

    private func sendFrame(_ f: [UInt8]) {
        if outHead < outQueue.count { if outQueue.count - outHead < 4096 { outQueue.append(f) }; return }
        let n = f.withUnsafeBytes { send(vmFD, $0.baseAddress, $0.count, 0) }
        if n < 0 && (errno == ENOBUFS || errno == EAGAIN) {
            outQueue.append(f)
            scheduleDrain()
        }
    }

    private func scheduleDrain() {
        guard !drainScheduled else { return }
        drainScheduled = true
        queue.asyncAfter(deadline: .now() + .microseconds(500)) { [weak self] in self?.drain() }
    }

    private func drain() {
        drainScheduled = false
        while outHead < outQueue.count {
            let n = outQueue[outHead].withUnsafeBytes { send(vmFD, $0.baseAddress, $0.count, 0) }
            if n < 0 && (errno == ENOBUFS || errno == EAGAIN) { scheduleDrain(); return }
            outHead += 1
        }
        outQueue.removeAll(keepingCapacity: true); outHead = 0
        for f in tcp.values where f.state == .established { f.pump() }
    }

    var canSend: Bool { outQueue.count - outHead < 64 }
    var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    // MARK: DHCP

    private func dhcp(_ d: UDPDatagram, from mac: MAC) {
        guard let m = DHCP.parse(d.payload),
              let (type, reply) = DHCP.reply(to: m, guest: Self.guestIP, server: Self.gateway, mask: Self.netmask, dns: Self.gateway) else { return }
        guestMAC = m.chaddr
        let udp = Frame.udp(src: Self.gateway, srcPort: 67, dst: .broadcast, dstPort: 68, payload: reply)
        for f in Frame.ip(dstMAC: m.chaddr, srcMAC: Self.mac, src: Self.gateway, dst: .broadcast, proto: IPProto.udp, transport: udp, id: nextID()) {
            sendFrame(f)
        }
        if type == DHCP.ack && m.type == DHCP.request && !leased {
            leased = true
            netLog.write("dhcp", "guest \(m.chaddr) has \(Self.guestIP)")
        }
    }

    // MARK: policy helpers

    /// The rules' verdict for a destination; the subnet's own addresses other than the host alias are never
    /// routed.
    private func verdict(_ ip: IPv4) -> NetPolicy.Verdict {
        if ip.raw >> 8 == Self.gateway.raw >> 8 && ip != Self.hostAlias { return .init(allow: false, reason: "router subnet") }
        return policy.decide(ip, names: names.names(ip))
    }

    private func describe(_ ip: IPv4, _ port: UInt16) -> String {
        if ip == Self.hostAlias { return "\(Self.hostAliasName):\(port)" }
        let n = names.names(ip)
        return "\(ip):\(port)" + (n.isEmpty ? "" : " (\(n.prefix(2).joined(separator: ", "))\(n.count > 2 ? ", …" : ""))")
    }

    private func blocked(_ proto: String, _ ip: IPv4, _ port: UInt16, _ v: NetPolicy.Verdict) {
        stats.blocked += 1
        netLog.writeLimited("block", "\(proto) \(describe(ip, port)): \(v.reason)", key: "\(proto) \(ip):\(port)")
    }

    /// The host-side address for a guest destination.
    private func real(_ ip: IPv4) -> IPv4 { ip == Self.hostAlias ? Self.loopback : ip }

    // MARK: TCP

    private func tcpIn(_ p: IPPacket, _ s: TCPSegment) {
        let key = FlowKey(guestPort: s.srcPort, remote: p.dst, remotePort: s.dstPort)
        if let f = tcp[key] { f.segment(s); return }
        guard s.flags.contains(.syn), !s.flags.contains(.ack) else {
            if !s.flags.contains(.rst) { resetUnknown(p, s) }
            return
        }
        let v = verdict(p.dst)
        guard v.allow, tcp.count < 4096 else {
            if !v.allow { blocked("tcp", p.dst, s.dstPort, v) }
            resetUnknown(p, s)
            return
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { resetUnknown(p, s); return }
        Self.prepare(fd)
        var addr = real(p.dst).sockaddr(port: s.dstPort)
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard rc == 0 || errno == EINPROGRESS else {
            close(fd)
            netLog.writeLimited("fail", "tcp \(describe(p.dst, s.dstPort)): \(String(cString: strerror(errno)))", key: "fail \(p.dst):\(s.dstPort)")
            resetUnknown(p, s)
            return
        }
        let flow = TCPFlow(syn: s, guestPort: s.srcPort, remoteIP: p.dst, remotePort: s.dstPort, fd: fd, owner: self)
        flow.label = describe(p.dst, s.dstPort)
        tcp[key] = flow
        connectDeadline[ObjectIdentifier(flow)] = now + 20
        setWriting(flow, true)   // writable = connected (or failed)
    }

    /// RST for a segment that belongs to no connection (or a refused SYN).
    private func resetUnknown(_ p: IPPacket, _ s: TCPSegment) {
        let seg: [UInt8]
        if s.flags.contains(.ack) {
            seg = Frame.tcp(src: p.dst, dst: Self.guestIP, srcPort: s.dstPort, dstPort: s.srcPort, seq: s.ack, ack: 0, flags: [.rst], window: 0)
        } else {
            seg = Frame.tcp(src: p.dst, dst: Self.guestIP, srcPort: s.dstPort, dstPort: s.srcPort, seq: 0, ack: s.seq &+ s.length,
                            flags: [.rst, .ack], window: 0)
        }
        sendIP(src: p.dst, proto: IPProto.tcp, transport: seg)
    }

    static func prepare(_ fd: Int32) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    func emit(_ flow: TCPFlow, seq: UInt32, ack: UInt32, flags: TCPFlags, window: UInt16, mss: UInt16?, windowScale: UInt8?, payload: ArraySlice<UInt8>) {
        let seg = Frame.tcp(src: flow.remoteIP, dst: Self.guestIP, srcPort: flow.remotePort, dstPort: flow.guestPort, seq: seq, ack: ack,
                            flags: flags, window: window, mss: mss, windowScale: windowScale, payload: payload)
        sendIP(src: flow.remoteIP, proto: IPProto.tcp, transport: seg)
    }

    private final class FlowIO {
        var read: DispatchSourceRead?, write: DispatchSourceWrite?
        var reading = false, writing = false
        var live = 0
    }

    private func io(_ f: TCPFlow) -> FlowIO {
        let id = ObjectIdentifier(f)
        if let x = flowIO[id] { return x }
        let x = FlowIO()
        flowIO[id] = x
        return x
    }

    func setReading(_ flow: TCPFlow, _ on: Bool) {
        let x = io(flow)
        guard on != x.reading, flow.state != .closed else { return }
        x.reading = on
        if x.read == nil {
            let s = DispatchSource.makeReadSource(fileDescriptor: flow.fd, queue: queue)
            s.setEventHandler { [weak flow] in flow?.hostReadable() }
            let fd = flow.fd
            s.setCancelHandler { [weak self, x] in self?.sourceGone(x, fd) }
            x.read = s; x.live += 1
            s.resume()   // on == true here
        } else if on { x.read!.resume() } else { x.read!.suspend() }
    }

    func setWriting(_ flow: TCPFlow, _ on: Bool) {
        let x = io(flow)
        guard on != x.writing, flow.state != .closed else { return }
        x.writing = on
        if x.write == nil {
            let s = DispatchSource.makeWriteSource(fileDescriptor: flow.fd, queue: queue)
            s.setEventHandler { [weak self, weak flow] in
                guard let self, let flow else { return }
                if flow.state == .connecting { self.connectDone(flow) } else { flow.flushToHost() }
            }
            let fd = flow.fd
            s.setCancelHandler { [weak self, x] in self?.sourceGone(x, fd) }
            x.write = s; x.live += 1
            s.resume()
        } else if on { x.write!.resume() } else { x.write!.suspend() }
    }

    private func sourceGone(_ x: FlowIO, _ fd: Int32) {
        x.live -= 1
        if x.live == 0 { close(fd) }
    }

    private func connectDone(_ flow: TCPFlow) {
        connectDeadline[ObjectIdentifier(flow)] = nil
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(flow.fd, SOL_SOCKET, SO_ERROR, &err, &len)
        setWriting(flow, false)
        if err == 0 {
            stats.tcpOpened += 1
            netLog.write("allow", "tcp \(flow.label)")
            flow.connected()
        } else {
            netLog.writeLimited("fail", "tcp \(flow.label): \(String(cString: strerror(err)))", key: "fail \(flow.remoteIP):\(flow.remotePort)")
            flow.connectFailed()
        }
    }

    func flowClosed(_ flow: TCPFlow, reset: Bool) {
        let key = FlowKey(guestPort: flow.guestPort, remote: flow.remoteIP, remotePort: flow.remotePort)
        if tcp[key] === flow { tcp[key] = nil }
        let id = ObjectIdentifier(flow)
        connectDeadline[id] = nil
        stats.bytesUp += flow.bytesUp; stats.bytesDown += flow.bytesDown
        if flow.bytesUp + flow.bytesDown > 0 || flow.inbound {
            let secs = String(format: "%.1f", Date().timeIntervalSince(flow.opened))
            netLog.write("close", "tcp \(flow.label): \(Self.size(flow.bytesUp)) up, \(Self.size(flow.bytesDown)) down, \(secs) s\(reset ? ", reset" : "")")
        }
        if reset {
            var l = linger(l_onoff: 1, l_linger: 0)
            setsockopt(flow.fd, SOL_SOCKET, SO_LINGER, &l, socklen_t(MemoryLayout<linger>.size))
        }
        let x = flowIO.removeValue(forKey: id)
        if let x, x.live > 0 {
            if let r = x.read { if !x.reading { r.resume() }; r.cancel() }
            if let w = x.write { if !x.writing { w.resume() }; w.cancel() }
        } else {
            close(flow.fd)
        }
    }

    static func size(_ n: Int) -> String { ByteSize(bytes: UInt64(n)).description }

    // MARK: port forwards

    /// A listening socket whose connections become TCP connections to a guest port.
    final class Listener {
        let fd: Int32
        let guestPort: UInt16
        let source: DispatchSourceRead
        let unixPath: String?

        init(forward f: PortForward, router: NetRouter) throws {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw VMacError(.io, "socket(): \(String(cString: strerror(errno)))") }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            var addr = f.bind.sockaddr(port: f.hostPort)
            let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            guard rc == 0, listen(fd, 64) == 0 else {
                let e = errno; Darwin.close(fd)
                throw VMacError(.io, "can't listen on \(f.bind):\(f.hostPort): \(String(cString: strerror(e)))")
            }
            self.fd = fd; guestPort = f.guestPort; unixPath = nil
            source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: router.queue)
            source.setEventHandler { [weak router, fd, guestPort] in router?.accept(fd, guestPort: guestPort) }
            source.resume()
        }

        init(unixPath path: String, guestPort: UInt16, router: NetRouter) throws {
            let dir = (path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw VMacError(.io, "socket(): \(String(cString: strerror(errno)))") }
            unlink(path)
            var addr = try ControlServer.address(path)
            let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
            guard rc == 0, listen(fd, 16) == 0 else {
                let e = errno; Darwin.close(fd)
                throw VMacError(.io, "can't listen on \(path): \(String(cString: strerror(e)))")
            }
            chmod(path, 0o600)
            self.fd = fd; self.guestPort = guestPort; unixPath = path
            source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: router.queue)
            source.setEventHandler { [weak router, fd, guestPort] in router?.accept(fd, guestPort: guestPort) }
            source.resume()
        }

        func close() {
            source.cancel()
            Darwin.close(fd)
            if let p = unixPath { unlink(p) }
        }
    }

    private func syncForwards() -> [String] {
        var want: [String: PortForward] = [:]
        var problems: [String] = []
        for raw in spec.forward {
            do { let f = try PortForward.parse(raw); want[f.description] = f } catch { problems.append("\(error)") }
        }
        for (k, l) in listeners where k != "ssh" && want[k] == nil {
            l.close(); listeners[k] = nil
            netLog.write("forward", "stopped \(k)")
        }
        for (k, f) in want.sorted(by: { $0.key < $1.key }) where listeners[k] == nil {
            do {
                listeners[k] = try Listener(forward: f, router: self)
                netLog.write("forward", "\(f.bind):\(f.hostPort) → guest port \(f.guestPort)")
            } catch {
                problems.append("forward \(k): \(error)")
                netLog.write("forward", "\(k) failed: \(error)")
            }
        }
        return problems
    }

    private func accept(_ lfd: Int32, guestPort: UInt16) {
        let c = Darwin.accept(lfd, nil, nil)
        guard c >= 0 else { return }
        Self.prepare(c)
        var port: UInt16 = 0
        for _ in 0..<16_384 {
            let p = nextEphemeral
            nextEphemeral = nextEphemeral >= 65_535 ? 49_152 : nextEphemeral + 1
            if tcp[FlowKey(guestPort: guestPort, remote: Self.gateway, remotePort: p)] == nil { port = p; break }
        }
        guard port != 0 else { close(c); return }
        let flow = TCPFlow(forwardTo: guestPort, from: Self.gateway, port: port, fd: c, owner: self)
        flow.label = "forward → guest port \(guestPort)"
        tcp[FlowKey(guestPort: guestPort, remote: Self.gateway, remotePort: port)] = flow
    }

    // MARK: UDP

    final class UDPFlow {
        let guestPort: UInt16
        let fd: Int32
        var source: DispatchSourceRead?
        var lastUsed: Double
        var peers = Set<IPv4>()
        var logged = Set<String>()
        init(guestPort: UInt16, fd: Int32, now: Double) { self.guestPort = guestPort; self.fd = fd; lastUsed = now }
        func close() { source?.cancel() }
    }

    private func udpOut(_ p: IPPacket, _ d: UDPDatagram) {
        let dst = p.dst
        if dst.isMulticast || dst == .broadcast || dst == Self.subnetBroadcast || dst == Self.gateway { return }
        let v = verdict(dst)
        guard v.allow else { blocked("udp", dst, d.dstPort, v); return }
        let flow: UDPFlow
        if let f = udp[d.srcPort] { flow = f } else {
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else { return }
            Self.prepare(fd)
            let f = UDPFlow(guestPort: d.srcPort, fd: fd, now: now)
            let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            s.setEventHandler { [weak self, weak f] in if let self, let f { self.udpReadable(f) } }
            s.setCancelHandler { Darwin.close(fd) }
            s.resume()
            f.source = s
            udp[d.srcPort] = f
            stats.udpFlows += 1
            flow = f
        }
        flow.lastUsed = now
        flow.peers.insert(dst)
        let k = "\(dst):\(d.dstPort)"
        if !flow.logged.contains(k), flow.logged.count < 32 {
            flow.logged.insert(k)
            netLog.write("allow", "udp \(describe(dst, d.dstPort))")
        }
        var addr = real(dst).sockaddr(port: d.dstPort)
        _ = d.payload.withUnsafeBytes { b in
            withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(flow.fd, b.baseAddress, b.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            } }
        }
    }

    private func udpReadable(_ f: UDPFlow) {
        var buf = [UInt8](repeating: 0, count: 65_536)
        for _ in 0..<64 {
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buf.withUnsafeMutableBytes { b in
                withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(f.fd, b.baseAddress, b.count, 0, $0, &len) } }
            }
            guard n >= 0 else { return }
            var src = IPv4(UInt32(bigEndian: from.sin_addr.s_addr))
            if src == Self.loopback { src = Self.hostAlias }
            guard f.peers.contains(src), verdict(src).allow else { continue }
            f.lastUsed = now
            sendUDP(from: src, port: UInt16(bigEndian: from.sin_port), to: f.guestPort, Array(buf[0..<n]))
        }
    }

    // MARK: DNS

    private struct DNSPending {
        var guestPort: UInt16, id: UInt16, question: DNS.Question, query: [UInt8], sent: Double, tries: Int
    }

    private func openHelperSockets() {
        dnsFD = socket(AF_INET, SOCK_DGRAM, 0)
        if dnsFD >= 0 {
            Self.prepare(dnsFD)
            let s = DispatchSource.makeReadSource(fileDescriptor: dnsFD, queue: queue)
            s.setEventHandler { [unowned self] in dnsReadable() }
            s.resume()
            dnsSource = s
        }
        icmpFD = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)   // unprivileged ping
        if icmpFD >= 0 {
            Self.prepare(icmpFD)
            let s = DispatchSource.makeReadSource(fileDescriptor: icmpFD, queue: queue)
            s.setEventHandler { [unowned self] in icmpReadable() }
            s.resume()
            icmpSource = s
        }
    }

    private func refreshNameservers() {
        guard now - nameserversRead > 5 || nameservers.isEmpty else { return }
        nameserversRead = now
        nameservers = DNS.systemNameservers()
    }

    private func dnsQuery(_ d: UDPDatagram) {
        guard let q = DNS.question(d.payload) else { return }
        stats.dnsQueries += 1
        let reply = { (r: [UInt8]) in self.sendUDP(from: Self.gateway, port: 53, to: d.srcPort, r) }
        if q.name == Self.hostAliasName {
            // Always answered (connections are what the rules decide), so `allow host` works at once instead of
            // after the guest's cached "no such name" expires.
            reply(DNS.response(to: d.payload, question: q, rcode: DNS.noError, addresses: q.type == DNS.typeA ? [Self.hostAlias] : []))
            return
        }
        if q.name == "vmac.internal" || q.name.hasSuffix(".vmac.internal") {
            reply(DNS.response(to: d.payload, question: q, rcode: DNS.nxDomain)); return
        }
        if let v = policy.decideName(q.name), !v.allow {
            stats.blocked += 1
            netLog.writeLimited("block", "dns \(q.name): \(v.reason)", key: "dns \(q.name)")
            reply(DNS.response(to: d.payload, question: q, rcode: DNS.nxDomain)); return
        }
        if q.type == DNS.typeAAAA {   // IPv4 only: an empty answer makes clients use A records at once
            reply(DNS.response(to: d.payload, question: q, rcode: DNS.noError)); return
        }
        refreshNameservers()
        guard let server = nameservers.first, dnsFD >= 0 else {
            reply(DNS.response(to: d.payload, question: q, rcode: DNS.servFail)); return
        }
        dnsNextID &+= 1
        let id = dnsNextID
        dnsPending[id] = DNSPending(guestPort: d.srcPort, id: q.id, question: q, query: d.payload, sent: now, tries: 1)
        sendDNS(d.payload, id: id, to: server)
    }

    private func sendDNS(_ query: [UInt8], id: UInt16, to server: IPv4) {
        var q = query
        Bytes.put16(&q, 0, id)
        var addr = server.sockaddr(port: 53)
        _ = q.withUnsafeBytes { b in
            withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(dnsFD, b.baseAddress, b.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            } }
        }
    }

    private func dnsReadable() {
        var buf = [UInt8](repeating: 0, count: 65_536)
        for _ in 0..<64 {
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buf.withUnsafeMutableBytes { b in
                withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(dnsFD, b.baseAddress, b.count, 0, $0, &len) } }
            }
            guard n >= 12 else { return }
            var r = Array(buf[0..<n])
            let src = IPv4(UInt32(bigEndian: from.sin_addr.s_addr))
            guard nameservers.contains(src), let p = dnsPending.removeValue(forKey: Bytes.be16(r, 0)) else { continue }
            Bytes.put16(&r, 0, p.id)
            let answers = DNS.answers(r)
            let chain = [p.question.name] + answers.flatMap { [$0.name] + ($0.target.map { [$0] } ?? []) }
            // A name in the CNAME chain may be blocked even if the one asked for isn't.
            if let (domain, allow) = policy.domainRule(chain), !allow {
                stats.blocked += 1
                netLog.writeLimited("block", "dns \(p.question.name): rule: block \(domain)", key: "dns \(p.question.name)")
                sendUDP(from: Self.gateway, port: 53, to: p.guestPort, DNS.response(to: p.query, question: p.question, rcode: DNS.nxDomain))
                continue
            }
            let addrs = answers.compactMap { a in a.address.map { ($0, a.ttl) } }
            for (ip, ttl) in addrs { for n in Set(chain) { names.learn(ip, n, ttl: ttl) } }
            if p.question.type == DNS.typeA {
                let what = addrs.isEmpty ? (DNS.rcode(r) == DNS.nxDomain ? "no such name" : "no address")
                    : addrs.prefix(3).map { $0.0.description }.joined(separator: ", ") + (addrs.count > 3 ? ", …" : "")
                netLog.write("dns", "\(p.question.name) → \(what)")
            }
            sendUDP(from: Self.gateway, port: 53, to: p.guestPort, r)
        }
    }

    // MARK: ping

    private struct PingKey: Hashable { var ip: IPv4, id: UInt16, seq: UInt16 }

    private func icmpOut(_ p: IPPacket) {
        let m = p.payload
        guard m.count >= 8, m[0] == 8 else { return }
        let id = Bytes.be16(m, 4), seq = Bytes.be16(m, 6)
        let data = Array(m[8...])
        if p.dst == Self.gateway || (p.dst == Self.hostAlias && policy.decide(Self.hostAlias).allow) {
            sendIP(src: p.dst, proto: IPProto.icmp, transport: Frame.icmpEcho(type: 0, id: id, seq: seq, data: data))
            return
        }
        let v = verdict(p.dst)
        guard v.allow, icmpFD >= 0 else { if !v.allow { blocked("ping", p.dst, 0, v) }; return }
        pings[PingKey(ip: p.dst, id: id, seq: seq)] = now
        let req = Frame.icmpEcho(type: 8, id: id, seq: seq, data: data)
        var addr = p.dst.sockaddr(port: 0)
        _ = req.withUnsafeBytes { b in
            withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(icmpFD, b.baseAddress, b.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            } }
        }
    }

    private func icmpReadable() {
        var buf = [UInt8](repeating: 0, count: 65_536)
        for _ in 0..<64 {
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buf.withUnsafeMutableBytes { b in
                withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(icmpFD, b.baseAddress, b.count, 0, $0, &len) } }
            }
            guard n > 0 else { return }
            var m = Array(buf[0..<n])
            if m[0] >> 4 == 4 { m = Array(m[(Int(m[0] & 0x0F) * 4)...]) }   // Darwin hands over the IP header too
            guard m.count >= 8, m[0] == 0 else { continue }
            let src = IPv4(UInt32(bigEndian: from.sin_addr.s_addr))
            let key = PingKey(ip: src, id: Bytes.be16(m, 4), seq: Bytes.be16(m, 6))
            guard pings.removeValue(forKey: key) != nil else { continue }
            sendIP(src: src, proto: IPProto.icmp, transport: Frame.icmpEcho(type: 0, id: key.id, seq: key.seq, data: Array(m[8...])))
        }
    }

    // MARK: clock

    private func tick() {
        let t = now
        for f in Array(tcp.values) { f.tick() }
        for (id, d) in connectDeadline where t > d {
            connectDeadline[id] = nil
            if let f = tcp.values.first(where: { ObjectIdentifier($0) == id }) {
                netLog.writeLimited("fail", "tcp \(f.label): no answer", key: "fail \(f.remoteIP):\(f.remotePort)")
                f.connectFailed()
            }
        }
        for (port, u) in udp where t - u.lastUsed > 120 { u.close(); udp[port] = nil }
        for (id, p) in dnsPending where t - p.sent > 2 {
            refreshNameservers()
            if p.tries < 3, !nameservers.isEmpty {
                var q = p
                q.tries += 1; q.sent = t
                dnsPending[id] = q
                sendDNS(p.query, id: id, to: nameservers[(p.tries) % nameservers.count])
            } else {
                dnsPending[id] = nil
                sendUDP(from: Self.gateway, port: 53, to: p.guestPort, DNS.response(to: p.query, question: p.question, rcode: DNS.servFail))
            }
        }
        for (k, s) in pings where t - s > 10 { pings[k] = nil }
        if t - lastHostScan > 30 {
            lastHostScan = t
            let a = Self.scanHostAddresses()
            if a != hostAddresses {
                hostAddresses = a
                policy = NetPolicy(allow: spec.allow, block: spec.block, hostAddresses: a + [Self.hostAlias])
            }
        }
    }

    /// This Mac's own IPv4 addresses (other than loopback): they count as "host", not internet or LAN.
    public static func scanHostAddresses() -> [IPv4] {
        var out = Set<IPv4>()
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var p = list
        while let i = p {
            if let a = i.pointee.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET) {
                let ip = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { IPv4(UInt32(bigEndian: $0.pointee.sin_addr.s_addr)) }
                if ip.raw >> 24 != 127 { out.insert(ip) }
            }
            p = i.pointee.ifa_next
        }
        return out.sorted()
    }
}

/// The per-VM traffic log (.vmac/net.log): connections, blocks, lookups. Rotated at 5 MB.
final class NetLog: @unchecked Sendable {
    let url: URL
    var enabled: Bool
    private var handle: FileHandle?
    private var limited: [String: Date] = [:]
    private let formatter: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f }()

    init(url: URL, enabled: Bool) { self.url = url; self.enabled = enabled }

    func write(_ kind: String, _ text: String) {
        guard enabled else { return }
        if handle == nil {
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            handle = try? FileHandle(forWritingTo: url)
            _ = try? handle?.seekToEnd()
        }
        guard let h = handle else { return }
        let line = "\(formatter.string(from: Date())) \(kind.padding(toLength: 7, withPad: " ", startingAt: 0)) \(text)\n"
        try? h.write(contentsOf: Data(line.utf8))
        if let size = try? h.offset(), size > 5 << 20 {
            try? h.close(); handle = nil
            let old = url.appendingPathExtension("1")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: url, to: old)
        }
    }

    /// Like write, but at most once per key every 10 s (a blocked app retrying shouldn't flood the log).
    func writeLimited(_ kind: String, _ text: String, key: String) {
        let t = Date()
        if let last = limited[key], t.timeIntervalSince(last) < 10 { return }
        if limited.count > 4096 { limited = limited.filter { t.timeIntervalSince($0.value) < 10 } }
        limited[key] = t
        write(kind, text)
    }
}
