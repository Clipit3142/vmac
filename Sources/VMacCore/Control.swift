import Foundation
import Darwin

// The per-VM control socket (PLAN.md §2, §10): HTTP/1.1 + JSON over a unix domain socket at
// <vm>/.vmac/control.sock, mode 0600. Being able to reach that file is the access capability (D5).
// One request per connection (Connection: close) keeps the server tiny; streaming endpoints come later.

public struct HTTPRequest: Sendable {
    public var method: String
    public var path: String
    public var query: [String: String]
    public var headers: [String: String]   // lowercased names
    public var body: Data

    public func json<T: Decodable>(_ type: T.Type) throws -> T {
        do { return try JSONDecoder().decode(type, from: body.isEmpty ? Data("{}".utf8) : body) } catch {
            throw VMacError(.usage, "invalid JSON body: \(error.localizedDescription)")
        }
    }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var contentType: String
    public var body: Data
    public var headers: [String: String]

    public init(status: Int, contentType: String = "application/json", body: Data, headers: [String: String] = [:]) {
        self.status = status; self.contentType = contentType; self.body = body; self.headers = headers
    }

    public static func json<T: Encodable>(_ value: T, status: Int = 200) -> HTTPResponse {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .iso8601
        var data = (try? enc.encode(value)) ?? Data("{}".utf8)
        data.append(0x0A)
        return HTTPResponse(status: status, body: data)
    }

    public static func error(_ e: VMacError, status: Int? = nil) -> HTTPResponse {
        let code: Int = status ?? {
            switch e.kind {
            case .usage: return 400
            case .notFound: return 404
            case .wrongState: return 409
            case .locked: return 423
            case .timeout: return 504
            default: return 500
            }
        }()
        return .json(APIError(error: .init(kind: "\(e.kind)", code: e.exitCode, message: e.message, hint: e.hint)), status: code)
    }

    static func reason(_ s: Int) -> String {
        [200: "OK", 202: "Accepted", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed",
         409: "Conflict", 413: "Payload Too Large", 423: "Locked", 500: "Internal Server Error", 504: "Gateway Timeout"][s] ?? "Status"
    }

    func serialized() -> Data {
        let extra = headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)\r\n" }.joined()
        var d = Data("HTTP/1.1 \(status) \(Self.reason(status))\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\n\(extra)Connection: close\r\n\r\n".utf8)
        d.append(body)
        return d
    }
}

public struct APIError: Codable, Sendable {
    public struct Body: Codable, Sendable { public var kind: String; public var code: Int32; public var message: String; public var hint: String? }
    public var error: Body
}

public enum HTTPParser {
    public static let maxHeaderBytes = 16 * 1024
    public static let maxBodyBytes = 8 * 1024 * 1024

    public enum Result { case complete(HTTPRequest), incomplete, invalid(String) }

    public static func parseRequest(_ data: Data) -> Result {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else {
            return data.count > maxHeaderBytes ? .invalid("headers too large") : .incomplete
        }
        guard let head = String(data: data[..<headerEnd.lowerBound], encoding: .utf8) else { return .invalid("headers aren't UTF-8") }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else { return .invalid("bad request line") }
        var headers: [String: String] = [:]
        for l in lines {
            guard let c = l.firstIndex(of: ":") else { continue }
            headers[l[..<c].lowercased().trimmingCharacters(in: .whitespaces)] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0 else { return .invalid("bad content-length") }
        guard length <= maxBodyBytes else { return .invalid("body too large") }
        let bodyStart = headerEnd.upperBound
        guard data.count - bodyStart >= length else { return .incomplete }
        let target = String(requestLine[1])
        var path = target, query: [String: String] = [:]
        if let q = target.firstIndex(of: "?") {
            path = String(target[..<q])
            for pair in target[target.index(after: q)...].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
                query[kv[0]] = kv.count > 1 ? kv[1] : ""
            }
        }
        return .complete(HTTPRequest(method: String(requestLine[0]).uppercased(), path: path, query: query, headers: headers,
                                     body: Data(data[bodyStart..<(bodyStart + length)])))
    }
}

/// Where a VM's socket actually lives. sun_path holds only 104 bytes, so deep VM folders get a short
/// socket under /tmp/vmac-<uid>/ (mode 0700) with a symlink at <vm>/.vmac/control.sock.
public enum ControlSocketPath {
    static let maxPath = 100

    public static func bindPath(for bundle: VMBundle) throws -> String {
        let p = bundle.controlSocketURL.path
        if p.utf8.count <= maxPath { return p }
        let dir = "/tmp/vmac-\(getuid())"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var st = stat()
        guard lstat(dir, &st) == 0, st.st_uid == getuid(), (st.st_mode & S_IFMT) == S_IFDIR else {
            throw VMacError(.io, "\(dir) isn't a private directory owned by you")
        }
        chmod(dir, 0o700)
        let name = (try? bundle.loadConfig().uuid.uuidString.prefix(12)).map(String.init) ?? String(UUID().uuidString.prefix(12))
        return "\(dir)/\(name).sock"
    }

    /// The path a client should connect to (follows the symlink for long paths).
    public static func connectPath(for bundle: VMBundle) -> String {
        let p = bundle.controlSocketURL.path
        if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: p) { return target }
        return p
    }
}

public final class ControlServer: @unchecked Sendable {
    public typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse

    let bindPath: String
    let linkPath: String?
    let handler: Handler
    let queue = DispatchQueue(label: "vmac.control.accept")
    var fd: Int32 = -1
    var source: DispatchSourceRead?

    public init(bundle: VMBundle, handler: @escaping Handler) throws {
        let bp = try ControlSocketPath.bindPath(for: bundle)
        self.bindPath = bp
        self.linkPath = bp == bundle.controlSocketURL.path ? nil : bundle.controlSocketURL.path
        self.handler = handler
    }

    /// For tests: bind at an explicit path.
    public init(path: String, handler: @escaping Handler) {
        self.bindPath = path; self.linkPath = nil; self.handler = handler
    }

    public func start() throws {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw VMacError(.io, "socket(): \(String(cString: strerror(errno)))") }
        unlink(bindPath)
        var addr = try Self.address(bindPath)
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) } }
        guard rc == 0 else { let e = errno; close(fd); throw VMacError(.io, "bind \(bindPath): \(String(cString: strerror(e)))") }
        chmod(bindPath, 0o600)
        guard listen(fd, 32) == 0 else { throw VMacError(.io, "listen(): \(String(cString: strerror(errno)))") }
        if let link = linkPath {
            unlink(link)
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: bindPath)
        }
        let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        s.setEventHandler { [weak self] in self?.acceptOne() }
        s.resume()
        source = s
    }

    public func stop() {
        source?.cancel()
        if fd >= 0 { close(fd); fd = -1 }
        unlink(bindPath)
        if let l = linkPath { unlink(l) }
    }

    private func acceptOne() {
        let c = accept(fd, nil, nil)
        guard c >= 0 else { return }
        var one: Int32 = 1
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let handler = self.handler
        Task.detached {
            let response: HTTPResponse
            switch Self.readRequest(c) {
            case .complete(let req): response = await handler(req)
            case .invalid(let why): response = .error(VMacError(.usage, why))
            case .incomplete: response = .error(VMacError(.usage, "incomplete request"))
            }
            Self.writeAll(c, response.serialized())
            close(c)
        }
    }

    static func readRequest(_ c: Int32) -> HTTPParser.Result {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(c, &buf, buf.count)
            if n <= 0 { return data.isEmpty ? .invalid("no request") : HTTPParser.parseRequest(data) }
            data.append(buf, count: n)
            let r = HTTPParser.parseRequest(data)
            if case .incomplete = r { continue }
            return r
        }
    }

    static func writeAll(_ c: Int32, _ d: Data) {
        d.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(c, raw.baseAddress! + off, raw.count - off)
                if n <= 0 { return }
                off += n
            }
        }
    }

    static func address(_ path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw VMacError(.io, "socket path too long: \(path)") }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return addr
    }
}

/// Client side, used by the CLI and the MCP server.
public struct ControlClient: Sendable {
    public struct Reply: Sendable {
        public var status: Int
        public var body: Data
        public var headers: [String: String] = [:]   // lowercased names
        public var ok: Bool { (200..<300).contains(status) }

        public func decode<T: Decodable>(_ type: T.Type) throws -> T {
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            return try dec.decode(type, from: body)
        }

        /// Throws the server's error as a VMacError when the status isn't 2xx.
        public func check() throws -> Reply {
            if ok { return self }
            if let e = try? JSONDecoder().decode(APIError.self, from: body) {
                throw VMacError(VMacError.Kind(rawValue: e.error.code) ?? .virtualization, e.error.message, hint: e.error.hint)
            }
            throw VMacError(.io, "control socket returned HTTP \(status)")
        }
    }

    public let path: String
    public init(bundle: VMBundle) { path = ControlSocketPath.connectPath(for: bundle) }
    public init(path: String) { self.path = path }

    public func get(_ target: String, timeout: Int = 10) throws -> Reply { try send("GET", target, timeout: timeout) }

    public func post<T: Encodable>(_ target: String, _ body: T, timeout: Int = 30) throws -> Reply {
        try send("POST", target, body: JSONEncoder().encode(body), timeout: timeout)
    }

    public func send(_ method: String, _ target: String, body: Data = Data(), timeout: Int = 10) throws -> Reply {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw VMacError(.io, "socket(): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = try ControlServer.address(path)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0 else {
            throw VMacError(.wrongState, "can't reach the VM's control socket (\(String(cString: strerror(errno))))",
                            hint: "is the VM running? `vmac status`")
        }
        var req = Data("\(method) \(target) HTTP/1.1\r\nHost: vmac\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        req.append(body)
        ControlServer.writeAll(fd, req)

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { throw VMacError(.timeout, "the VM didn't answer within \(timeout)s") }
                throw VMacError(.io, "read: \(String(cString: strerror(errno)))")
            }
            if n == 0 { break }
            data.append(buf, count: n)
        }
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[..<headerEnd.lowerBound], encoding: .utf8),
              let statusText = head.split(separator: " ").dropFirst().first, let status = Int(statusText) else {
            throw VMacError(.io, "malformed reply from control socket")
        }
        var headers: [String: String] = [:]
        for l in head.components(separatedBy: "\r\n").dropFirst() {
            guard let c = l.firstIndex(of: ":") else { continue }
            headers[l[..<c].lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        return Reply(status: status, body: Data(data[headerEnd.upperBound...]), headers: headers)
    }
}

// MARK: API types shared by host, CLI and (later) MCP

public struct HostStatus: Codable, Sendable {
    public var name: String
    public var state: String            // starting | running | paused | stopping | suspending | stopped | error
    public var pausedReason: String?    // "user" | "storage: …"
    public var mode: String             // headless | window | fullscreen
    public var inputMode: String        // shared | api | user
    public var windowVisible: Bool
    public var pid: Int32
    public var startedAt: Date
    public var restoredFromSuspend: Bool
    public var ip: String?
    public var cpu: Int
    public var memory: String
    public var display: String
    public var storage: [DriveHealth]

    public init(name: String, state: String, pausedReason: String?, mode: String, inputMode: String, windowVisible: Bool, pid: Int32,
                startedAt: Date, restoredFromSuspend: Bool, ip: String?, cpu: Int, memory: String, display: String,
                storage: [DriveHealth]) {
        self.name = name; self.state = state; self.pausedReason = pausedReason; self.mode = mode; self.inputMode = inputMode
        self.windowVisible = windowVisible; self.pid = pid; self.startedAt = startedAt
        self.restoredFromSuspend = restoredFromSuspend; self.ip = ip; self.cpu = cpu; self.memory = memory
        self.display = display; self.storage = storage
    }
}

public struct PowerRequest: Codable, Sendable {
    public enum Action: String, Codable, Sendable, CaseIterable { case stop, forceStop, pause, resume, suspend }
    public var action: Action
    public init(action: Action) { self.action = action }
}

public struct WindowRequest: Codable, Sendable {
    public var mode: WindowMode
    /// Host screen to show it on (see WindowSpec.screen); nil keeps the current/configured one.
    public var screen: String?
    public init(mode: WindowMode, screen: String? = nil) { self.mode = mode; self.screen = screen }
}

public struct InputModeRequest: Codable, Sendable {
    public var mode: InputMode
    public init(mode: InputMode) { self.mode = mode }
}

/// The full list of shared folders a running VM should have (`vmac share add/remove` while it runs).
public struct SharesRequest: Codable, Sendable {
    public var shares: [ShareSpec]
    public init(shares: [ShareSpec]) { self.shares = shares }
}

public struct OKReply: Codable, Sendable {
    public var ok: Bool = true
    public var state: String
    public var message: String?
    public init(state: String, message: String? = nil) { self.state = state; self.message = message }
}


/// `network: vmac` state of a running VM (`GET /v1/net`), and the reply to new rules (`POST /v1/net` with a
/// NetworkSpec): problems are forwards that couldn't listen.
public struct NetReply: Codable, Sendable {
    public var status: NetRouter.Status
    public var problems: [String]
    public init(status: NetRouter.Status, problems: [String] = []) { self.status = status; self.problems = problems }
}
