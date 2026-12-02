import Foundation

/// What a TCP flow needs from the router: sending segments to the guest, watching its host socket.
protocol TCPFlowOwner: AnyObject {
    func emit(_ flow: TCPFlow, seq: UInt32, ack: UInt32, flags: TCPFlags, window: UInt16, mss: UInt16?, windowScale: UInt8?, payload: ArraySlice<UInt8>)
    func setReading(_ flow: TCPFlow, _ on: Bool)
    func setWriting(_ flow: TCPFlow, _ on: Bool)
    func flowClosed(_ flow: TCPFlow, reset: Bool)
    /// False while frames to the guest are queuing up; the owner calls `pump()` again when they drain.
    var canSend: Bool { get }
    var now: Double { get }
}

/// A byte FIFO that drops from the front cheaply.
struct ByteQueue {
    private var buf: [UInt8] = []
    private var head = 0
    var count: Int { buf.count - head }
    var isEmpty: Bool { count == 0 }

    mutating func append(_ p: UnsafeRawBufferPointer) { buf.append(contentsOf: p) }
    mutating func append<C: Collection>(_ c: C) where C.Element == UInt8 { buf.append(contentsOf: c) }
    mutating func drop(_ n: Int) {
        head += min(n, count)
        if head == buf.count { buf.removeAll(keepingCapacity: true); head = 0 }
        else if head > 1 << 16, head * 2 > buf.count { buf.removeFirst(head); head = 0 }
    }
    func slice(_ from: Int, _ len: Int) -> ArraySlice<UInt8> { buf[(head + from)..<(head + from + len)] }
    func withFront<R>(_ body: (UnsafeRawBufferPointer) -> R) -> R {
        buf.withUnsafeBytes { body(UnsafeRawBufferPointer(rebasing: $0[head...])) }
    }
}

/// One TCP connection between the guest and the router, the router's end standing in for the real peer.
/// The other half is an ordinary host socket (`fd`): bytes are relayed between the two, with flow control
/// both ways (the guest's window limits what we send; a full host socket shrinks the window we advertise).
/// The link to the guest is a local socket pair, so loss is rare: in-order receive, go-back-N resend.
final class TCPFlow: @unchecked Sendable {
    enum State { case connecting, synSent, synReceived, established, closed }

    static let sendCap = 1 << 20          // host → guest bytes held (unacked + unsent)
    static let recvCap = 256 * 1024       // guest → host bytes held before the window closes
    static let baseRTO = 0.3

    let guestPort: UInt16, remoteIP: IPv4, remotePort: UInt16
    /// Opened from the host side (a port forward) rather than by the guest.
    let inbound: Bool
    weak var owner: TCPFlowOwner?
    var fd: Int32
    var state: State
    var label = ""                        // for the traffic log
    let opened = Date()
    var bytesUp = 0, bytesDown = 0        // up: guest → host

    // Toward the guest.
    let iss: UInt32
    var sndUna: UInt32, sndNxt: UInt32, sndMax: UInt32
    var sndWnd: UInt32 = 65_535
    var sndShift: UInt8 = 0, rcvShift: UInt8 = 0
    var mss = 536
    var sendBuf = ByteQueue()             // first byte has sequence number sndUna
    var hostEOF = false
    var finSeq: UInt32?
    var finAcked = false

    // From the guest.
    var rcvNxt: UInt32 = 0
    var recvBuf = ByteQueue()
    var guestFin = false, shutWrite = false
    var lastWindow = 0

    // Resend timer.
    var deadline: Double?
    var rto = baseRTO
    var retries = 0
    var dupAcks = 0
    var readingOn = false

    /// The guest sent a SYN; the router is connecting `fd` to the real destination.
    init(syn s: TCPSegment, guestPort: UInt16, remoteIP: IPv4, remotePort: UInt16, fd: Int32, owner: TCPFlowOwner) {
        self.guestPort = guestPort; self.remoteIP = remoteIP; self.remotePort = remotePort
        self.fd = fd; self.owner = owner; inbound = false
        state = .connecting
        iss = UInt32.random(in: 0...UInt32.max)
        sndUna = iss; sndNxt = iss; sndMax = iss
        rcvNxt = s.seq &+ 1
        sndWnd = UInt32(s.window)   // never scaled on a SYN
        if let w = s.windowScale { sndShift = w; rcvShift = 3 }
        mss = min(1460, Int(s.mss ?? 536))
    }

    /// A host connection to a forwarded port: open a connection to the guest.
    init(forwardTo guestPort: UInt16, from remoteIP: IPv4, port remotePort: UInt16, fd: Int32, owner: TCPFlowOwner) {
        self.guestPort = guestPort; self.remoteIP = remoteIP; self.remotePort = remotePort
        self.fd = fd; self.owner = owner; inbound = true
        state = .synSent
        iss = UInt32.random(in: 0...UInt32.max)
        sndUna = iss; sndNxt = iss &+ 1; sndMax = sndNxt
        sendSyn()
    }

    private var now: Double { owner?.now ?? 0 }

    // MARK: handshake

    /// The host socket connected: answer the guest's SYN.
    func connected() {
        guard state == .connecting else { return }
        state = .synReceived
        sndNxt = iss &+ 1; sndMax = sndNxt
        sendSyn()
    }

    /// The real destination refused or didn't answer.
    func connectFailed() {
        guard state == .connecting else { return }
        owner?.emit(self, seq: 0, ack: rcvNxt, flags: [.rst, .ack], window: 0, mss: nil, windowScale: nil, payload: [])
        close(reset: false)
    }

    private func sendSyn() {
        let flags: TCPFlags = state == .synSent ? [.syn] : [.syn, .ack]
        let ws: UInt8? = state == .synSent ? 3 : (rcvShift > 0 ? rcvShift : nil)
        owner?.emit(self, seq: iss, ack: state == .synSent ? 0 : rcvNxt, flags: flags, window: UInt16(min(65_535, Self.recvCap)),
                    mss: 1460, windowScale: ws, payload: [])
        deadline = now + rto
    }

    // MARK: segments from the guest

    func segment(_ s: TCPSegment) {
        if s.flags.contains(.rst) {
            // Accept a reset that fits: in SYN-SENT it must ack our SYN, otherwise it must be in the window.
            let ok = state == .synSent ? s.ack == iss &+ 1 : (Seq.le(rcvNxt, s.seq) && Seq.lt(s.seq, rcvNxt &+ UInt32(max(1, windowBytes))))
            if ok || s.seq == rcvNxt { close(reset: true) }
            return
        }
        switch state {
        case .connecting, .closed:
            return
        case .synSent:
            guard s.flags.contains([.syn, .ack]), s.ack == iss &+ 1 else {
                if s.flags.contains(.ack) { owner?.emit(self, seq: s.ack, ack: 0, flags: [.rst], window: 0, mss: nil, windowScale: nil, payload: []) }
                return
            }
            rcvNxt = s.seq &+ 1
            if let w = s.windowScale { sndShift = w; rcvShift = 3 } else { sndShift = 0; rcvShift = 0 }
            mss = min(1460, Int(s.mss ?? 536))
            sndUna = s.ack
            sndWnd = UInt32(s.window)
            becomeEstablished()
            sendAck()
            return
        case .synReceived:
            if s.flags.contains(.syn) { sendSyn(); return }   // our SYN-ACK got lost
            guard s.flags.contains(.ack), s.ack == iss &+ 1 else { return }
            sndUna = s.ack
            becomeEstablished()
        case .established:
            if s.flags.contains(.syn) { sendAck(); return }
        }
        if s.flags.contains(.ack) { processAck(s) }
        processData(s)
        checkDone()
    }

    private func becomeEstablished() {
        state = .established
        deadline = nil; retries = 0; rto = Self.baseRTO
        readingOn = true
        owner?.setReading(self, true)
    }

    private func processAck(_ s: TCPSegment) {
        let ack = s.ack
        if Seq.lt(sndUna, ack) && Seq.le(ack, sndMax) {
            let advance = Int(ack &- sndUna)
            sendBuf.drop(min(advance, sendBuf.count))
            if let f = finSeq, Seq.lt(f, ack) { finAcked = true }
            sndUna = ack
            if Seq.lt(sndNxt, sndUna) { sndNxt = sndUna }
            retries = 0; dupAcks = 0; rto = Self.baseRTO
            deadline = sndUna == sndNxt ? nil : now + rto
            if !readingOn, !hostEOF, sendBuf.count < Self.sendCap / 2 { readingOn = true; owner?.setReading(self, true) }
        } else if ack == sndUna, s.payload.isEmpty, !s.flags.contains(.fin), sndUna != sndNxt {
            dupAcks += 1
            if dupAcks == 3 { resendFirst() }
        }
        if Seq.le(sndUna, ack) { sndWnd = UInt32(s.window) << sndShift }
        pump()
    }

    private func processData(_ s: TCPSegment) {
        var payload = s.payload[...]
        var seq = s.seq
        var fin = s.flags.contains(.fin)
        guard !payload.isEmpty || fin else { return }
        if guestFin { sendAck(); return }   // a resend of what we already have
        if Seq.lt(seq, rcvNxt) {
            let dup = Int(rcvNxt &- seq)
            if dup > payload.count { sendAck(); return }
            payload = payload.dropFirst(dup)
            seq = rcvNxt
        }
        guard seq == rcvNxt else { sendAck(); return }   // out of order: drop, the guest resends
        let take = min(payload.count, Self.recvCap - recvBuf.count)
        if take > 0 {
            recvBuf.append(payload.prefix(take))
            rcvNxt = rcvNxt &+ UInt32(take)
            bytesUp += take
        }
        if take < payload.count { fin = false }
        if fin { rcvNxt = rcvNxt &+ 1; guestFin = true }
        sendAck()   // before flushing, which may finish the connection
        flushToHost()
    }

    // MARK: host socket

    /// Writes what the guest sent to the host socket; the rest waits for writability.
    func flushToHost() {
        guard state != .closed else { return }
        while !recvBuf.isEmpty {
            let n = recvBuf.withFront { write(fd, $0.baseAddress, $0.count) }
            if n > 0 { recvBuf.drop(n); continue }
            if n < 0 && (errno == EAGAIN || errno == EINTR) { owner?.setWriting(self, true); return }
            abort()
            return
        }
        owner?.setWriting(self, false)
        if guestFin && !shutWrite { shutdown(fd, SHUT_WR); shutWrite = true }
        // The window was nearly closed and has opened again: tell the guest.
        if state == .established, lastWindow < 2 * mss, windowBytes >= 4 * mss { sendAck() }
        checkDone()
    }

    func hostReadable() {
        guard state == .established, !hostEOF else { return }
        let room = Self.sendCap - sendBuf.count
        guard room > 0 else { readingOn = false; owner?.setReading(self, false); return }
        var tmp = [UInt8](repeating: 0, count: min(room, 128 * 1024))
        let n = tmp.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if n > 0 {
            sendBuf.append(tmp[0..<n])
            bytesDown += n
            pump()
        } else if n == 0 {
            hostEOF = true
            readingOn = false
            owner?.setReading(self, false)
            pump()
            checkDone()
        } else if errno != EAGAIN && errno != EINTR {
            abort()
        }
    }

    // MARK: sending to the guest

    var windowBytes: Int { Self.recvCap - recvBuf.count }

    private var advertised: UInt16 {
        UInt16(min(65_535, windowBytes >> Int(rcvShift)))
    }

    private func sendAck() {
        send(seq: sndNxt, flags: [.ack], payload: [])
    }

    private func send(seq: UInt32, flags: TCPFlags, payload: ArraySlice<UInt8>) {
        let w = advertised
        lastWindow = Int(w) << Int(rcvShift)
        owner?.emit(self, seq: seq, ack: rcvNxt, flags: flags, window: w, mss: nil, windowScale: nil, payload: payload)
    }

    /// Sends what the guest's window allows, then the FIN once the host side has ended.
    func pump() {
        guard state == .established, let owner else { return }
        while owner.canSend {
            let offset = Int(sndNxt &- sndUna)
            if let f = finSeq, sndNxt == f &+ 1 { break }   // everything, FIN included, is out
            let unsent = sendBuf.count - offset
            if unsent > 0 {
                let room = Int(sndWnd) - offset
                if room <= 0 {
                    if deadline == nil { deadline = now + rto }   // persist: probe the window later
                    break
                }
                let n = min(unsent, room, mss)
                send(seq: sndNxt, flags: n == unsent ? [.ack, .psh] : [.ack], payload: sendBuf.slice(offset, n))
                sndNxt = sndNxt &+ UInt32(n)
            } else if hostEOF {
                finSeq = sndNxt
                send(seq: sndNxt, flags: [.fin, .ack], payload: [])
                sndNxt = sndNxt &+ 1
            } else {
                break
            }
            if Seq.lt(sndMax, sndNxt) { sndMax = sndNxt }
            if deadline == nil { deadline = now + rto }
        }
    }

    private func resendFirst() {
        let n = min(sendBuf.count, mss)
        if n > 0 { send(seq: sndUna, flags: [.ack], payload: sendBuf.slice(0, n)) }
        else if let f = finSeq, f == sndUna { send(seq: f, flags: [.fin, .ack], payload: []) }
    }

    /// Called by the router's clock.
    func tick() {
        guard let d = deadline, now >= d else { return }
        retries += 1
        rto = min(rto * 2, 8)
        switch state {
        case .synSent, .synReceived:
            if retries > 6 { abort(); return }
            sendSyn()
        case .established:
            if sndUna == sndNxt {
                // Nothing in flight: either a zero-window probe is due or the timer is stale.
                if sndWnd == 0 && sendBuf.count > 0 {
                    send(seq: sndUna &- 1, flags: [.ack], payload: [])
                    deadline = now + rto
                } else { deadline = nil; retries = 0 }
                return
            }
            if retries > 10 { abort(); return }
            sndNxt = sndUna   // go back N
            deadline = now + rto
            pump()
        case .connecting, .closed:
            deadline = nil
        }
    }

    // MARK: ending

    private func checkDone() {
        if state == .established, guestFin, shutWrite, finAcked { close(reset: false) }
    }

    /// Resets both sides.
    func abort() {
        guard state != .closed else { return }
        if state != .connecting {
            owner?.emit(self, seq: sndNxt, ack: rcvNxt, flags: [.rst, .ack], window: 0, mss: nil, windowScale: nil, payload: [])
        } else {
            owner?.emit(self, seq: 0, ack: rcvNxt, flags: [.rst, .ack], window: 0, mss: nil, windowScale: nil, payload: [])
        }
        close(reset: true)
    }

    /// `reset`: the host socket is closed with a reset rather than a FIN.
    func close(reset: Bool) {
        guard state != .closed else { return }
        state = .closed
        deadline = nil
        owner?.flowClosed(self, reset: reset)
    }
}
