import Foundation

// A small Model Context Protocol server (stdio transport: one JSON-RPC message per line), enough for
// tools: initialize, ping, tools/list, tools/call, cancellation. PLAN.md §12.

/// Any JSON value. Sendable, so tool arguments and results can cross tasks freely.
public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else if let o = try? c.decode([String: JSONValue].self) { self = .object(o) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "not JSON") }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n):
            // Whole numbers go out as integers (ids, counts), the rest as doubles.
            if n.rounded() == n, abs(n) < 9.0e15 { try c.encode(Int64(n)) } else { try c.encode(n) }
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    public var object: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }
    public var double: Double? {
        switch self {
        case .number(let n): return n
        case .string(let s): return Double(s)   // some clients send numbers as strings
        default: return nil
        }
    }
    public var int: Int? { double.map { Int($0) } }

    /// Encodes any Encodable value as JSON (for structured tool results).
    public static func from<T: Encodable>(_ value: T) -> JSONValue {
        guard let d = try? JSONEncoder().encode(value), let v = try? JSONDecoder().decode(JSONValue.self, from: d) else { return .null }
        return v
    }

    public func compactString() -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? enc.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
                     ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    public init(stringLiteral v: String) { self = .string(v) }
    public init(integerLiteral v: Int) { self = .number(Double(v)) }
    public init(floatLiteral v: Double) { self = .number(v) }
    public init(booleanLiteral v: Bool) { self = .bool(v) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(Dictionary(elements) { $1 }) }
    public init(nilLiteral: ()) { self = .null }
}

// MARK: tools

public enum MCPContent: Sendable, Equatable {
    case text(String)
    case image(Data, mime: String)

    var json: JSONValue {
        switch self {
        case .text(let t): return ["type": "text", "text": .string(t)]
        case .image(let d, let mime): return ["type": "image", "data": .string(d.base64EncodedString()), "mimeType": .string(mime)]
        }
    }
}

public struct MCPToolResult: Sendable {
    public var content: [MCPContent]
    public var isError: Bool
    public init(_ content: [MCPContent], isError: Bool = false) { self.content = content; self.isError = isError }
    public static func text(_ t: String) -> MCPToolResult { MCPToolResult([.text(t)]) }
    public static func error(_ t: String) -> MCPToolResult { MCPToolResult([.text(t)], isError: true) }
}

/// The arguments of one tool call, with typed accessors that throw clear usage errors.
public struct MCPArgs: Sendable {
    public let raw: [String: JSONValue]
    public init(_ value: JSONValue?) { raw = value?.object ?? [:] }

    public func string(_ k: String) -> String? {
        guard let v = raw[k] else { return nil }
        if case .null = v { return nil }
        return v.string ?? v.double.map { $0.rounded() == $0 ? String(Int($0)) : String($0) }
    }
    public func double(_ k: String) -> Double? { raw[k]?.double }
    public func int(_ k: String) -> Int? { raw[k]?.int }
    public func bool(_ k: String) -> Bool? {
        guard let v = raw[k] else { return nil }
        if let b = v.bool { return b }
        if let s = v.string?.lowercased() { return s == "true" ? true : s == "false" ? false : nil }
        return nil
    }
    /// A string list; a single string counts as a one-element list.
    public func strings(_ k: String) -> [String]? {
        guard let v = raw[k] else { return nil }
        if let s = v.string { return [s] }
        return v.array?.compactMap(\.string)
    }

    public func required(_ k: String) throws -> String {
        guard let s = string(k), !s.isEmpty else { throw VMacError(.usage, "missing argument \"\(k)\"") }
        return s
    }
    public func requiredDouble(_ k: String) throws -> Double {
        guard let d = double(k) else { throw VMacError(.usage, "missing or non-numeric argument \"\(k)\"") }
        return d
    }
}

public struct MCPTool: Sendable {
    public typealias Handler = @Sendable (MCPArgs) async throws -> MCPToolResult
    public var name: String
    public var title: String
    public var description: String
    public var inputSchema: JSONValue
    public var readOnly: Bool
    public var destructive: Bool
    public var handler: Handler

    public init(name: String, title: String, description: String, properties: [String: JSONValue] = [:],
                required: [String] = [], readOnly: Bool = false, destructive: Bool = false, handler: @escaping Handler) {
        self.name = name; self.title = title; self.description = description
        self.inputSchema = ["type": "object", "properties": .object(properties),
                            "required": .array(required.map { .string($0) }), "additionalProperties": false]
        self.readOnly = readOnly; self.destructive = destructive; self.handler = handler
    }

    var listing: JSONValue {
        ["name": .string(name), "title": .string(title), "description": .string(description), "inputSchema": inputSchema,
         "annotations": ["title": .string(title), "readOnlyHint": .bool(readOnly), "destructiveHint": .bool(destructive),
                         "openWorldHint": false]]
    }
}

// MARK: server

public final class MCPServer: @unchecked Sendable {   // mutable state is guarded by `lock`
    public static let protocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    let name: String
    let version: String
    let instructions: String
    let tools: [String: MCPTool]
    let order: [String]
    private let lock = NSLock()
    private var running: [String: Task<Void, Never>] = [:]

    public init(name: String, version: String, instructions: String, tools: [MCPTool]) {
        self.name = name; self.version = version; self.instructions = instructions
        self.tools = Dictionary(tools.map { ($0.name, $0) }) { a, _ in a }
        self.order = tools.map(\.name)
    }

    /// Handles one incoming line; returns the response line, or nil for notifications.
    public func handle(line: String) async -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let msg = try? JSONDecoder().decode(JSONValue.self, from: Data(trimmed.utf8)), msg.object != nil else {
            return Self.errorLine(id: .null, code: -32700, message: "parse error")
        }
        guard let method = msg["method"]?.string else {
            return nil   // a response to something we never ask; ignore
        }
        let id = msg["id"]
        let params = msg["params"]
        guard let id else {
            notification(method, params)
            return nil
        }
        do {
            let result = try await request(method, params)
            return Self.line(["jsonrpc": "2.0", "id": id, "result": result])
        } catch let e as RPCError {
            return Self.errorLine(id: id, code: e.code, message: e.message)
        } catch {
            return Self.errorLine(id: id, code: -32603, message: "\(error)")
        }
    }

    struct RPCError: Error { var code: Int; var message: String }

    func request(_ method: String, _ params: JSONValue?) async throws -> JSONValue {
        switch method {
        case "initialize":
            let asked = params?["protocolVersion"]?.string ?? Self.protocolVersions[0]
            let version = Self.protocolVersions.contains(asked) ? asked : Self.protocolVersions[0]
            return ["protocolVersion": .string(version),
                    "capabilities": ["tools": ["listChanged": false]],
                    "serverInfo": ["name": .string(name), "title": "vmac", "version": .string(self.version)],
                    "instructions": .string(instructions)]
        case "ping":
            return [:]
        case "tools/list":
            return ["tools": .array(order.compactMap { tools[$0]?.listing })]
        case "tools/call":
            guard let toolName = params?["name"]?.string else { throw RPCError(code: -32602, message: "missing tool name") }
            guard let tool = tools[toolName] else { throw RPCError(code: -32602, message: "unknown tool: \(toolName)") }
            let result: MCPToolResult
            do {
                result = try await tool.handler(MCPArgs(params?["arguments"]))
            } catch let e as VMacError {
                result = .error(e.message + (e.hint.map { "\nhint: \($0)" } ?? ""))
            } catch is CancellationError {
                result = .error("cancelled")
            } catch {
                result = .error("\(error)")
            }
            return ["content": .array(result.content.map(\.json)), "isError": .bool(result.isError)]
        default:
            throw RPCError(code: -32601, message: "method not found: \(method)")
        }
    }

    func notification(_ method: String, _ params: JSONValue?) {
        if method == "notifications/cancelled", let id = params?["requestId"] {
            let key = id.compactString()
            let t = lock.withLock { running[key] }
            t?.cancel()
        }
    }

    static func line(_ v: JSONValue) -> String { v.compactString() }   // compact JSON never contains a raw newline

    static func errorLine(id: JSONValue, code: Int, message: String) -> String {
        line(["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(code)), "message": .string(message)]])
    }

    // MARK: stdio loop

    /// Reads requests from `input` until EOF and writes responses to `output`. Requests run concurrently
    /// (a long `wait_for` doesn't hold up a `ping`); writes are serialized.
    public func serve(input: FileHandle, output: FileHandle) async {
        let writeLock = NSLock()
        let write: @Sendable (String) -> Void = { s in
            writeLock.withLock { output.write(Data((s + "\n").utf8)) }
        }
        let lines = AsyncStream<String> { cont in
            let t = Thread {
                var buffer = Data()
                while true {
                    let chunk = input.availableData
                    if chunk.isEmpty { break }
                    buffer.append(chunk)
                    while let nl = buffer.firstIndex(of: 0x0A) {
                        let lineData = buffer[buffer.startIndex..<nl]
                        buffer.removeSubrange(buffer.startIndex...nl)
                        cont.yield(String(decoding: lineData, as: UTF8.self))
                    }
                }
                if !buffer.isEmpty { cont.yield(String(decoding: buffer, as: UTF8.self)) }
                cont.finish()
            }
            t.start()
        }
        for await line in lines {
            let key = Self.requestKey(line)
            // Register under the lock, so a fast request can't finish (and unregister) before it's registered.
            lock.withLock {
                let task = Task {
                    if let reply = await self.handle(line: line) { write(reply) }
                    if let key { self.lock.withLock { _ = self.running.removeValue(forKey: key) } }
                }
                if let key { running[key] = task }
            }
        }
        // EOF: the client is gone. Don't wait for slow tools whose answers nobody will read.
        let left = lock.withLock { Array(running.values) }
        left.forEach { $0.cancel() }
    }

    static func requestKey(_ line: String) -> String? {
        guard let msg = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
              msg["method"]?.string == "tools/call", let id = msg["id"] else { return nil }
        return id.compactString()
    }
}
