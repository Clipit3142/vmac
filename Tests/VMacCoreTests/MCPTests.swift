import Foundation
import Testing
@testable import VMacCore

@Suite struct JSONValueTests {
    @Test func roundTrips() throws {
        let text = #"{"a":1,"b":[true,null,"x"],"c":{"d":2.5}}"#
        let v = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        #expect(v["a"]?.int == 1)
        #expect(v["b"]?.array?.first?.bool == true)
        #expect(v["c"]?["d"]?.double == 2.5)
        #expect(v.compactString() == text)          // whole numbers stay integers, keys sorted
    }

    @Test func argsAreForgiving() {
        let a = MCPArgs(["x": "12", "y": 3.0, "keys": "cmd+c", "list": ["a", "b"], "flag": "true", "none": nil])
        #expect(a.double("x") == 12)               // numbers sent as strings
        #expect(a.string("y") == "3")
        #expect(a.strings("keys") == ["cmd+c"])    // a single string is a one-element list
        #expect(a.strings("list") == ["a", "b"])
        #expect(a.bool("flag") == true)
        #expect(a.string("none") == nil)
        #expect(throws: VMacError.self) { try a.required("missing") }
    }
}

@Suite struct MCPServerTests {
    func server() -> MCPServer {
        let echo = MCPTool(name: "echo", title: "Echo", description: "Echo text.",
                           properties: ["text": ["type": "string"]], required: ["text"], readOnly: true) { a in
            .text(try a.required("text"))
        }
        let fail = MCPTool(name: "fail", title: "Fail", description: "Always fails.") { _ in
            throw VMacError(.wrongState, "dev isn't running", hint: "start it with vm_start")
        }
        let pic = MCPTool(name: "pic", title: "Picture", description: "An image.") { _ in
            MCPToolResult([.image(Data([1, 2, 3]), mime: "image/png"), .text("3 bytes")])
        }
        return MCPServer(name: "vmac", version: "0.1.0", instructions: "be careful", tools: [echo, fail, pic])
    }

    func call(_ s: MCPServer, _ line: String) async throws -> JSONValue {
        let reply = try #require(await s.handle(line: line))
        #expect(!reply.contains("\n"))
        return try JSONDecoder().decode(JSONValue.self, from: Data(reply.utf8))
    }

    @Test func initializeNegotiatesVersion() async throws {
        let s = server()
        let r = try await call(s, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#)
        #expect(r["id"]?.int == 1)
        #expect(r["result"]?["protocolVersion"]?.string == "2025-03-26")
        #expect(r["result"]?["serverInfo"]?["name"]?.string == "vmac")
        #expect(r["result"]?["instructions"]?.string == "be careful")
        #expect(r["result"]?["capabilities"]?["tools"] != nil)
        // An unknown version gets our newest.
        let r2 = try await call(s, #"{"jsonrpc":"2.0","id":"a","method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#)
        #expect(r2["id"]?.string == "a")
        #expect(r2["result"]?["protocolVersion"]?.string == MCPServer.protocolVersions[0])
    }

    @Test func listsTools() async throws {
        let r = try await call(server(), #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let tools = try #require(r["result"]?["tools"]?.array)
        #expect(tools.compactMap { $0["name"]?.string } == ["echo", "fail", "pic"])
        #expect(tools[0]["inputSchema"]?["required"] == ["text"])
        #expect(tools[0]["annotations"]?["readOnlyHint"]?.bool == true)
    }

    @Test func callsTools() async throws {
        let s = server()
        let ok = try await call(s, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo","arguments":{"text":"hi"}}}"#)
        #expect(ok["result"]?["isError"]?.bool == false)
        #expect(ok["result"]?["content"]?.array?.first?["text"]?.string == "hi")

        // Tool failures are results with isError, so the model sees the message and the hint.
        let bad = try await call(s, #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"fail","arguments":{}}}"#)
        #expect(bad["result"]?["isError"]?.bool == true)
        #expect(bad["result"]?["content"]?.array?.first?["text"]?.string?.contains("hint: start it") == true)

        let img = try await call(s, #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"pic"}}"#)
        let first = img["result"]?["content"]?.array?.first
        #expect(first?["type"]?.string == "image")
        #expect(first?["mimeType"]?.string == "image/png")
        #expect(first?["data"]?.string == "AQID")
    }

    @Test func protocolErrors() async throws {
        let s = server()
        let unknownTool = try await call(s, #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"nope"}}"#)
        #expect(unknownTool["error"]?["code"]?.int == -32602)
        let unknownMethod = try await call(s, #"{"jsonrpc":"2.0","id":7,"method":"resources/list"}"#)
        #expect(unknownMethod["error"]?["code"]?.int == -32601)
        let garbage = try await call(s, "{not json")
        #expect(garbage["error"]?["code"]?.int == -32700)
        // Notifications get no reply.
        #expect(await s.handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
        let pong = try await call(s, #"{"jsonrpc":"2.0","id":8,"method":"ping"}"#)
        #expect(pong["result"] == [:])
    }

    @Test func servesOverPipes() async throws {
        let inPipe = Pipe(), outPipe = Pipe()
        let s = server()
        let done = Task { await s.serve(input: inPipe.fileHandleForReading, output: outPipe.fileHandleForWriting) }
        let requests = [
            #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo","arguments":{"text":"a\nb"}}}"#,
        ]
        inPipe.fileHandleForWriting.write(Data((requests.joined(separator: "\n") + "\n").utf8))
        try inPipe.fileHandleForWriting.close()
        await done.value
        try await Task.sleep(for: .milliseconds(200))   // replies are written by request tasks
        try outPipe.fileHandleForWriting.close()
        let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let lines = out.split(separator: "\n")
        #expect(lines.count == 2)
        #expect(out.contains(#""text":"a\nb""#))      // the newline travels escaped, never raw
    }
}

@Suite struct LLMGuideTests {
    @Test func pointerIsIdempotent() throws {
        let original = "# My project\n\nSome notes.\n"
        let once = LLMGuide.upsertPointer(in: original)
        #expect(once.hasPrefix(original))
        #expect(once.contains(LLMGuide.markerBegin))
        #expect(LLMGuide.upsertPointer(in: once) == once)
        let removed = try #require(LLMGuide.removePointer(from: once))
        #expect(removed == original)
        #expect(LLMGuide.removePointer(from: original) == nil)
        // A changed block is replaced in place.
        let edited = once.replacingOccurrences(of: "## macOS VM (vmac)", with: "## old heading")
        #expect(LLMGuide.upsertPointer(in: edited) == once)
    }

    @Test func mcpConfigMergesAndRemoves() throws {
        let existing = Data(#"{"mcpServers":{"other":{"command":"x"}},"keep":true}"#.utf8)
        let merged = try LLMGuide.mcpConfig(merging: existing, command: "/u/bin/vmac")
        let v = try JSONDecoder().decode(JSONValue.self, from: merged)
        #expect(v["keep"]?.bool == true)
        #expect(v["mcpServers"]?["other"]?["command"]?.string == "x")
        #expect(v["mcpServers"]?["vmac"]?["command"]?.string == "/u/bin/vmac")
        #expect(v["mcpServers"]?["vmac"]?["args"] == ["mcp"])
        let removed = try #require(try LLMGuide.mcpConfig(removingFrom: merged))
        let r = try JSONDecoder().decode(JSONValue.self, from: removed)
        #expect(r["mcpServers"]?["vmac"] == nil && r["mcpServers"]?["other"] != nil)
        #expect(try LLMGuide.mcpConfig(removingFrom: removed) == nil)
        #expect(throws: VMacError.self) { try LLMGuide.mcpConfig(merging: Data("[1]".utf8), command: "x") }
        // Fresh file.
        let fresh = try JSONDecoder().decode(JSONValue.self, from: LLMGuide.mcpConfig(merging: nil, command: "vmac"))
        #expect(fresh["mcpServers"]?["vmac"]?["type"]?.string == "stdio")
    }

    @Test func skillHasFrontMatter() {
        let s = LLMGuide.skill()
        #expect(s.hasPrefix("---\nname: vmac\ndescription: \"Drive "))
        #expect(LLMGuide.skill(description: #"a "b": c"#).contains(#"description: "a \"b\": c""#))
        #expect(s.contains("\n---\n\n# vmac"))
    }
}

@Suite struct StrictScopeTests {
    @Test func cwdOutsideRootFindsNothing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vmac-scope-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for vm in ["proj/vm1", "elsewhere/vm2"] {
            let dir = root.appendingPathComponent(vm)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try VMConfig(name: dir.lastPathComponent).save(to: dir)
        }
        let scope = root.appendingPathComponent("proj").path
        // An agent scoped to proj/ whose cwd wandered to elsewhere/ still can't reach vm2.
        let wandered = Discovery(cwd: root.appendingPathComponent("elsewhere"), environment: ["VMAC_SCOPE": "strict", "VMAC_SCOPE_ROOT": scope])
        #expect(throws: VMacError.self) { try wandered.resolve(nil, environment: [:]) }
        #expect(throws: VMacError.self) { try wandered.resolve("vm2", environment: [:]) }
        #expect(throws: VMacError.self) { try wandered.resolve(nil, environment: ["VMAC_VM": "../elsewhere/vm2"]) }
        // ../ tricks from inside the scope fail too.
        let inside = Discovery(cwd: root.appendingPathComponent("proj"), environment: ["VMAC_SCOPE": "strict", "VMAC_SCOPE_ROOT": scope])
        #expect(throws: VMacError.self) { try inside.resolve("../elsewhere/vm2", environment: [:]) }
        #expect(try inside.resolve(nil, environment: [:]).root.lastPathComponent == "vm1")
    }
}
