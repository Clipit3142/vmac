import Foundation
import Testing
@testable import VMacCore

@Suite struct HTTPParserTests {
    @Test func parsesRequestWithBodyAndQuery() throws {
        let raw = "POST /v1/power?x=1&name=a%20b HTTP/1.1\r\nHost: vmac\r\nContent-Length: 18\r\n\r\n{\"action\":\"pause\"}"
        guard case .complete(let r) = HTTPParser.parseRequest(Data(raw.utf8)) else { Issue.record("not parsed"); return }
        #expect(r.method == "POST")
        #expect(r.path == "/v1/power")
        #expect(r.query == ["x": "1", "name": "a b"])
        #expect(r.headers["host"] == "vmac")
        #expect(try r.json(PowerRequest.self).action == .pause)
    }

    @Test func waitsForWholeBody() {
        let raw = "POST /v1/power HTTP/1.1\r\nContent-Length: 50\r\n\r\n{\"act"
        guard case .incomplete = HTTPParser.parseRequest(Data(raw.utf8)) else { Issue.record("should be incomplete"); return }
        guard case .incomplete = HTTPParser.parseRequest(Data("GET / HTTP/1.1\r\nHost".utf8)) else { Issue.record("headers incomplete"); return }
    }

    @Test func rejectsGarbage() {
        guard case .invalid = HTTPParser.parseRequest(Data("hello\r\n\r\n".utf8)) else { Issue.record("should be invalid"); return }
        let huge = "POST / HTTP/1.1\r\nContent-Length: \(HTTPParser.maxBodyBytes + 1)\r\n\r\n"
        guard case .invalid = HTTPParser.parseRequest(Data(huge.utf8)) else { Issue.record("should reject huge body"); return }
    }
}

@Suite struct ControlSocketTests {
    @Test func roundTripOverUnixSocket() async throws {
        let path = "/tmp/vmac-test-\(getpid())-\(Int.random(in: 0..<1_000_000)).sock"
        let server = ControlServer(path: path) { req in
            switch (req.method, req.path) {
            case ("GET", "/v1/status"): return .json(OKReply(state: "running"))
            case ("POST", "/v1/power"):
                guard let p = try? req.json(PowerRequest.self) else { return .error(VMacError(.usage, "bad body")) }
                return .json(OKReply(state: p.action.rawValue), status: 202)
            default: return .error(VMacError(.notFound, "no endpoint"))
            }
        }
        try server.start()
        defer { server.stop() }

        // Owner-only permissions: the socket is the access capability.
        let mode = (try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)

        let client = ControlClient(path: path)
        let status = try client.get("/v1/status").check().decode(OKReply.self)
        #expect(status.state == "running")

        let power = try client.post("/v1/power", PowerRequest(action: .suspend))
        #expect(power.status == 202)
        #expect(try power.decode(OKReply.self).state == "suspend")

        let missing = try client.get("/v1/nope")
        #expect(missing.status == 404)
        #expect(throws: VMacError.self) { try missing.check() }
    }

    @Test func clearErrorWhenNothingListens() {
        let client = ControlClient(path: "/tmp/vmac-nobody-\(getpid()).sock")
        #expect(throws: VMacError.self) { try client.get("/v1/status") }
    }

    @Test func longVMPathsGetShortSocket() throws {
        let deep = URL(fileURLWithPath: "/tmp/" + String(repeating: "very-long-folder-name/", count: 6) + "vm")
        let p = try ControlSocketPath.bindPath(for: VMBundle(root: deep))
        #expect(p.utf8.count < 104)
        #expect(p.hasPrefix("/tmp/vmac-\(getuid())/"))
    }
}

@Suite struct StorageGuardTests {
    func guardFor(_ disks: [(String, URL, ByteSize)]) -> StorageGuard {
        StorageGuard(disks: disks.map { StorageGuard.Disk(drive: $0.0, imageURL: $0.1, reserve: $0.2) })
    }

    @Test func levelsAndPauseDecisions() throws {
        let img = FileManager.default.temporaryDirectory.appendingPathComponent("guard-\(UUID().uuidString).img")
        try Data().write(to: img)
        defer { try? FileManager.default.removeItem(at: img) }
        let g = guardFor([("usb", img, .gib(10))])

        let ok = g.check { _ in ByteSize.gib(50).bytes }
        #expect(ok.first?.level == .ok)
        #expect(StorageGuard.pauseReason(ok) == nil)

        let low = g.check { _ in ByteSize.gib(5).bytes }
        #expect(low.first?.level == .low)
        #expect(StorageGuard.pauseReason(low) == nil)

        let critical = g.check { _ in ByteSize.gib(1).bytes }
        #expect(critical.first?.level == .critical)
        #expect(StorageGuard.pauseReason(critical)?.contains("usb") == true)
        #expect(!StorageGuard.canResume(critical))

        // Resume only with headroom above the pause threshold (no flapping).
        #expect(!StorageGuard.canResume(g.check { _ in ByteSize.gib(3).bytes }))
        #expect(StorageGuard.canResume(g.check { _ in ByteSize.gib(5).bytes }))
    }

    @Test func missingDriveIsReportedAndPauses() {
        let g = guardFor([("gone", URL(fileURLWithPath: "/Volumes/not-here-\(UUID().uuidString)/boot.img"), .gib(10))])
        let h = g.check { _ in ByteSize.gib(100).bytes }
        #expect(h.first?.level == .missing)
        #expect(StorageGuard.pauseReason(h)?.contains("disconnected") == true)
    }

    @Test func oneEntryPerDrive() throws {
        let a = FileManager.default.temporaryDirectory.appendingPathComponent("a-\(UUID().uuidString).img")
        let b = FileManager.default.temporaryDirectory.appendingPathComponent("b-\(UUID().uuidString).img")
        try Data().write(to: a); try Data().write(to: b)
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        let g = guardFor([("same", a, .gib(10)), ("same", b, .gib(10))])
        #expect(g.check { _ in ByteSize.gib(50).bytes }.count == 1)
    }
}

@Suite struct InputModeTests {
    @Test func policy() {
        #expect(InputMode.shared.userInputAllowed && InputMode.shared.apiInputAllowed)
        #expect(!InputMode.api.userInputAllowed && InputMode.api.apiInputAllowed)
        #expect(InputMode.user.userInputAllowed && !InputMode.user.apiInputAllowed)
    }

    @Test func lockedOutIsHTTP423AndRoundTrips() throws {
        let r = HTTPResponse.error(VMacError(.locked, "locked out"))
        #expect(r.status == 423)
        let reply = ControlClient.Reply(status: r.status, body: r.body)
        do { _ = try reply.check(); Issue.record("should throw") } catch let e as VMacError {
            #expect(e.kind == .locked)
            #expect(e.exitCode == 8)
        }
    }

    @Test func requestDecodes() throws {
        let raw = "POST /v1/input-mode HTTP/1.1\r\nContent-Length: 15\r\n\r\n{\"mode\":\"api\"}\n"
        guard case .complete(let req) = HTTPParser.parseRequest(Data(raw.utf8)) else { Issue.record("not parsed"); return }
        #expect(try req.json(InputModeRequest.self).mode == .api)
        #expect(throws: VMacError.self) {
            try HTTPRequest(method: "POST", path: "/", query: [:], headers: [:], body: Data(#"{"mode":"nobody"}"#.utf8)).json(InputModeRequest.self)
        }
    }
}
