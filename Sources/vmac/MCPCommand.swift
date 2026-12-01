import ArgumentParser
import Foundation
import VMacCore

// `vmac mcp`: a stdio MCP server over the control socket and guest SSH (PLAN.md §12). Scope is strict:
// only VMs at or below the folder it was started in (§8).

struct MCPCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Run an MCP server on stdin/stdout for LLM agents (scope: VMs at or below this folder).",
        discussion: """
        Agents launch this themselves; `vmac llm install` writes the .mcp.json that tells Claude Code how.
        Manual setup for other clients: command `vmac`, args ["mcp"], working directory = the project.
        """
    )

    @MainActor
    func run() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).standardizedFileURL
        // Anything this process looks up from here on is confined to the root, CLI helpers included.
        setenv("VMAC_SCOPE", "strict", 1)
        setenv("VMAC_SCOPE_ROOT", root.path, 1)
        // stdout carries the protocol. Keep a private handle to it and point fd 1 at stderr, so a stray
        // print() from shared CLI code can never corrupt the stream.
        let proto = dup(STDOUT_FILENO)
        dup2(STDERR_FILENO, STDOUT_FILENO)
        let output = FileHandle(fileDescriptor: proto, closeOnDealloc: true)
        let tools = MCPTools(scope: MCPScope(root: root)).all
        let server = MCPServer(name: "vmac", version: VMacCLI.configuration.version, instructions: LLMGuide.mcpInstructions, tools: tools)
        Output.err("vmac mcp: serving VMs at or below \(root.path)")
        await server.serve(input: .standardInput, output: output)
    }
}

/// Which VMs the server may touch.
struct MCPScope: Sendable {
    let root: URL
    let defaultVM = ProcessInfo.processInfo.environment["VMAC_VM"]

    var discovery: Discovery {
        Discovery(cwd: root, environment: ["VMAC_SCOPE": "strict", "VMAC_SCOPE_ROOT": root.path])
    }

    func bundle(_ a: MCPArgs) throws -> VMBundle {
        try discovery.resolve(a.string("vm") ?? defaultVM, environment: [:])
    }

    func running(_ a: MCPArgs) throws -> (ControlClient, VMBundle, String) {
        let b = try bundle(a)
        let name = (try? b.loadConfig().name) ?? b.root.lastPathComponent
        guard b.runningPID != nil else {
            throw VMacError(.wrongState, "\(name) isn't running", hint: "start it with vm_start")
        }
        return (ControlClient(bundle: b), b, name)
    }
}

struct MCPTools: Sendable {
    let scope: MCPScope

    // MARK: schema helpers

    static let vm: [String: JSONValue] = [
        "vm": ["type": "string", "description": "VM folder (relative to the project) or VM name. Optional when the project has one VM."],
    ]
    static let shotAfter: [String: JSONValue] = [
        "screenshot_after": ["type": "boolean", "description": "Also return a screenshot taken just after the action (default false)."],
    ]
    static func number(_ d: String) -> JSONValue { ["type": "number", "description": .string(d)] }
    static func string(_ d: String) -> JSONValue { ["type": "string", "description": .string(d)] }
    static func bool(_ d: String) -> JSONValue { ["type": "boolean", "description": .string(d)] }
    static func props(_ extra: [String: JSONValue], shot: Bool = false) -> [String: JSONValue] {
        var p = vm.merging(extra) { $1 }
        if shot { p.merge(shotAfter) { $1 } }
        return p
    }
    static let region: JSONValue = [
        "type": "array", "items": ["type": "number"], "minItems": 4, "maxItems": 4,
        "description": "Only this part of the screen: [x, y, width, height] in screenshot pixels.",
    ]
    static let modifiers: JSONValue = [
        "type": "array", "items": ["type": "string", "enum": ["cmd", "shift", "option", "ctrl", "fn"]],
        "description": "Modifier keys held during the action, e.g. [\"cmd\"] for cmd-click.",
    ]

    var all: [MCPTool] {
        [vmList, vmStatus, vmStart, vmStop,
         screenshot, screenText, findText, waitFor,
         click, move, drag, scroll, typeText, pressKeys,
         runCommand, readFile, writeFile, open, clipboardGet, clipboardSet]
    }

    // MARK: lifecycle

    var vmList: MCPTool {
        MCPTool(name: "vm_list", title: "List VMs", description: "List the VMs in this project (at or below its folder) and whether they're running.",
                readOnly: true) { _ in
            let d = scope.discovery
            let rows = d.findBelow(d.cwd).compactMap { b -> String? in
                guard let c = try? b.loadConfig() else { return nil }
                return "\(c.name)  \(b.runningPID != nil ? "running" : "stopped")  \(d.relative(b.root))"
            }
            return .text(rows.isEmpty ? "no VMs in \(d.cwd.path)" : rows.joined(separator: "\n"))
        }
    }

    var vmStatus: MCPTool {
        MCPTool(name: "vm_status", title: "VM status", description: "State (running, stopped, suspended…), IP address, display size and input mode of a VM.",
                properties: Self.vm, readOnly: true) { a in
            let b = try scope.bundle(a)
            let s = try VMStatus.of(b, drives: DriveScanner.scan())
            struct Brief: Encodable { var name, state: String; var pausedReason, mode, inputMode, ip, uptime: String?; var cpu: Int; var memory, display, network: String }
            let brief = Brief(name: s.name, state: s.state, pausedReason: s.pausedReason, mode: s.mode, inputMode: s.inputMode, ip: s.ip,
                              uptime: s.uptime, cpu: s.cpu, memory: s.memory, display: s.display, network: s.network)
            return .text(JSONValue.from(brief).compactString())
        }
    }

    var vmStart: MCPTool {
        MCPTool(name: "vm_start", title: "Start VM",
                description: "Boot a stopped VM (or resume a suspended one) and wait until it's ready. Waiting for the desktop takes about a minute.",
                properties: Self.props([
                    "wait": ["type": "string", "enum": ["desktop", "ssh", "running"], "description": "What to wait for (default desktop: logged in and settled)."],
                    "window": Self.bool("Show the VM in a window on the user's screen (default: the VM's configured mode, usually headless)."),
                ])) { a in
            let b = try scope.bundle(a)
            let cfg = try b.loadConfig()
            if b.runningPID != nil { return .text("\(cfg.name) is already running") }
            let until = StartWait(rawValue: a.string("wait") ?? "desktop") ?? .desktop
            let mode: WindowMode = a.bool("window") == true ? .window : cfg.window.default == .fullscreen ? .window : cfg.window.default
            let t0 = Date()
            try await HostLauncher.launch(bundle: b, name: cfg.name, mode: mode, recovery: false, json: true)
            let phases = try await StartupTimer.wait(bundle: b, cfg: cfg, since: t0, until: until)
            return .text("\(cfg.name) is ready (\(until.rawValue), \(String(format: "%.0f", phases.last?.1 ?? 0)) s)")
        }
    }

    var vmStop: MCPTool {
        MCPTool(name: "vm_stop", title: "Stop VM",
                description: "Stop the VM. Shuts it down cleanly (apps may ask to save; power is cut after 90 s), or suspends it if the VM's stop action is suspend (vm_start then resumes with apps still open). shutdown: true always shuts down; force: true cuts power at once and loses unsaved work in the VM.",
                properties: Self.props(["force": Self.bool("Cut power immediately."), "shutdown": Self.bool("Shut down even if the stop action is suspend.")]),
                destructive: true) { a in
            let b = try scope.bundle(a)
            let cfg = try b.loadConfig()
            guard b.runningPID != nil else { return .text("\(cfg.name) isn't running") }
            let state = try await PowerControl.stopPerConfig(b, name: cfg.name, action: cfg.performance.stopAction, shutdown: a.bool("shutdown") == true,
                                                             force: a.bool("force") == true, timeout: 150, quiet: true)
            return .text(state == "suspended" ? "\(cfg.name) suspended (vm_start resumes it)" : "\(cfg.name) stopped")
        }
    }

    // MARK: screen

    var screenshot: MCPTool {
        MCPTool(name: "screenshot", title: "Screenshot",
                description: "See the VM's screen. Coordinates for the input tools are pixels of this image (default 1280 px wide). A full-screen shot also sets that scale.",
                properties: Self.props([
                    "max_width": Self.number("Downscale to at most this width (default 1280; 0 = full resolution). Changes the coordinate scale."),
                    "region": Self.region,
                    "format": ["type": "string", "enum": ["jpeg", "png"], "description": "Image format (default jpeg)."],
                ]), readOnly: true) { a in
            let (client, _, name) = try scope.running(a)
            let q = query(["maxWidth": a.int("max_width").map(String.init), "format": a.string("format"), "region": try Self.regionString(a)])
            let r = try client.get("/v1/screen" + q, timeout: 30).check()
            let info = ShotInfo(headers: r.headers)
            return MCPToolResult([.image(r.body, mime: info?.format == "png" ? "image/png" : "image/jpeg"),
                                  .text(Self.describe(info, name: name, region: a.raw["region"] != nil))])
        }
    }

    var screenText: MCPTool {
        MCPTool(name: "screen_text", title: "Read screen text",
                description: "All text on the VM's screen (OCR), one line each with the center to click, in screenshot pixels. Cheaper than a screenshot for reading menus, dialogs and lists.",
                properties: Self.props(["region": Self.region]), readOnly: true) { a in
            let (client, _, _) = try scope.running(a)
            let r = try client.get("/v1/screen/text" + query(["region": try Self.regionString(a)]), timeout: 60).check().decode(TextReply.self)
            guard !r.items.isEmpty else { return .text("(no text found)") }
            return .text(r.items.map(Self.line).joined(separator: "\n"))
        }
    }

    var findText: MCPTool {
        MCPTool(name: "find_text", title: "Find text",
                description: "Locate text on screen (case-insensitive, tolerates small OCR errors). Returns matches with the center to click, best first.",
                properties: Self.props(["text": Self.string("The text to look for, e.g. a button label."), "region": Self.region]),
                required: ["text"], readOnly: true) { a in
            let (client, _, _) = try scope.running(a)
            let text = try a.required("text")
            let r = try client.get("/v1/screen/find" + query(["text": text, "region": try Self.regionString(a)]), timeout: 60).check().decode(TextReply.self)
            guard !r.items.isEmpty else { return .text("\"\(text)\" not found on screen") }
            return .text(r.items.prefix(10).map(Self.line).joined(separator: "\n"))
        }
    }

    var waitFor: MCPTool {
        MCPTool(name: "wait_for", title: "Wait for screen",
                description: "Wait until something happens on screen. Give exactly one of text, gone, stable_ms, change or desktop.",
                properties: Self.props([
                    "text": Self.string("Wait until this text appears."),
                    "gone": Self.string("Wait until this text disappears."),
                    "stable_ms": Self.number("Wait until the screen hasn't changed for this many milliseconds."),
                    "change": Self.bool("Wait until anything on screen changes."),
                    "desktop": Self.bool("Wait until the desktop is up and settled after boot or login."),
                    "timeout_ms": Self.number("Give up after this long (default 10000)."),
                ], shot: true), readOnly: true) { a in
            let (client, _, _) = try scope.running(a)
            let timeout = a.int("timeout_ms") ?? 10_000
            let req = WaitRequest(text: a.string("text"), gone: a.string("gone"), stableMs: a.int("stable_ms"),
                                  change: a.bool("change"), desktop: a.bool("desktop"), timeoutMs: timeout,
                                  screenshotAfter: a.bool("screenshot_after"))
            do {
                let r = try client.post("/v1/screen/wait", req, timeout: timeout / 1000 + 20).check().decode(WaitReply.self)
                var msg = "ok after \(r.waitedMs) ms"
                if let m = r.match { msg += ": " + Self.line(m) }
                return Self.withShot(msg, r.screenshot, r.shot)
            } catch let e as VMacError where e.kind == .timeout {
                return .error("timed out after \(timeout) ms (\(e.message)); take a screenshot to see what's on screen")
            }
        }
    }

    // MARK: input

    var click: MCPTool {
        MCPTool(name: "click", title: "Click",
                description: "Click at x,y (screenshot pixels). Use clicks: 2 for a double click, button: right for a context menu.",
                properties: Self.props([
                    "x": Self.number("X in screenshot pixels."), "y": Self.number("Y in screenshot pixels."),
                    "button": ["type": "string", "enum": ["left", "right", "middle"], "description": "Mouse button (default left)."],
                    "clicks": Self.number("1 (default), 2 for double click, 3 for triple click."),
                    "modifiers": Self.modifiers,
                ], shot: true), required: ["x", "y"]) { a in
            try pointer(a, .click)
        }
    }

    var move: MCPTool {
        MCPTool(name: "move", title: "Move pointer", description: "Move the pointer to x,y without clicking (e.g. to reveal a tooltip or hover menu).",
                properties: Self.props(["x": Self.number("X in screenshot pixels."), "y": Self.number("Y in screenshot pixels.")], shot: true),
                required: ["x", "y"]) { a in
            try pointer(a, .move)
        }
    }

    var drag: MCPTool {
        MCPTool(name: "drag", title: "Drag", description: "Press at x,y, move to to_x,to_y and release (select text, move windows, drag files).",
                properties: Self.props([
                    "x": Self.number("Start X."), "y": Self.number("Start Y."),
                    "to_x": Self.number("End X."), "to_y": Self.number("End Y."),
                    "button": ["type": "string", "enum": ["left", "right", "middle"], "description": "Mouse button (default left)."],
                    "modifiers": Self.modifiers,
                ], shot: true), required: ["x", "y", "to_x", "to_y"]) { a in
            try pointer(a, .drag)
        }
    }

    func pointer(_ a: MCPArgs, _ action: PointerRequest.Action) throws -> MCPToolResult {
        let (client, _, _) = try scope.running(a)
        let req = PointerRequest(action: action, x: try a.requiredDouble("x"), y: try a.requiredDouble("y"),
                                 toX: action == .drag ? try a.requiredDouble("to_x") : nil,
                                 toY: action == .drag ? try a.requiredDouble("to_y") : nil,
                                 button: a.string("button").flatMap(MouseButton.init(rawValue:)), count: a.int("clicks"),
                                 modifiers: a.strings("modifiers"), screenshotAfter: a.bool("screenshot_after"))
        return try Self.inputResult(client.post("/v1/input/pointer", req, timeout: 30))
    }

    var scroll: MCPTool {
        MCPTool(name: "scroll", title: "Scroll",
                description: "Scroll by lines at x,y (default: where the pointer is). dy > 0 scrolls down (content moves up), dy < 0 up; dx for sideways.",
                properties: Self.props([
                    "x": Self.number("X to scroll at (optional)."), "y": Self.number("Y to scroll at (optional)."),
                    "dy": Self.number("Lines down (negative: up)."), "dx": Self.number("Lines right (negative: left)."),
                ], shot: true)) { a in
            let (client, _, _) = try scope.running(a)
            let req = ScrollRequest(x: a.double("x"), y: a.double("y"), dx: a.double("dx"), dy: a.double("dy"), screenshotAfter: a.bool("screenshot_after"))
            return try Self.inputResult(client.post("/v1/input/scroll", req, timeout: 30))
        }
    }

    var typeText: MCPTool {
        MCPTool(name: "type_text", title: "Type text",
                description: "Type text into whatever has keyboard focus (click the field first). Newlines press Return. Characters the keyboard can't produce are pasted.",
                properties: Self.props(["text": Self.string("The text to type.")], shot: true), required: ["text"]) { a in
            let (client, _, _) = try scope.running(a)
            guard let text = a.string("text") else { throw VMacError(.usage, "missing argument \"text\"") }
            let req = TypeRequest(text: text, screenshotAfter: a.bool("screenshot_after"))
            return try Self.inputResult(client.post("/v1/input/type", req, timeout: max(30, text.count / 10 + 30)))
        }
    }

    var pressKeys: MCPTool {
        MCPTool(name: "press_keys", title: "Press keys",
                description: "Press key chords in order, e.g. \"cmd+space\", [\"cmd+a\", \"delete\"], \"return\", \"escape\", \"cmd+shift+g\". Named keys: return, tab, space, delete, escape, up, down, left, right, home, end, pageup, pagedown, f1–f12.",
                properties: Self.props([
                    "keys": ["description": "One chord or a list of chords.",
                             "anyOf": [["type": "string"], ["type": "array", "items": ["type": "string"]]]],
                ], shot: true), required: ["keys"]) { a in
            let (client, _, _) = try scope.running(a)
            let keys = (a.strings("keys") ?? []).flatMap { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
            guard !keys.isEmpty else { throw VMacError(.usage, "missing argument \"keys\"") }
            return try Self.inputResult(client.post("/v1/input/key", KeyRequest(keys: keys, screenshotAfter: a.bool("screenshot_after")), timeout: 30))
        }
    }

    // MARK: guest

    var runCommand: MCPTool {
        MCPTool(name: "run_command", title: "Run command in VM",
                description: "Run a shell command (/bin/sh -c) inside the VM as its admin user and return exit status and output. Prefer this to clicking whenever a task can be done from a shell.",
                properties: Self.props([
                    "command": Self.string("Shell command line, e.g. \"sw_vers\" or \"ls -la ~/Desktop | head\"."),
                    "root": Self.bool("Run as root (sudo)."),
                    "gui": Self.bool("Run inside the logged-in desktop session (needed for open, osascript talking to apps, screencapture)."),
                    "timeout_s": Self.number("Give up after this many seconds (default 120)."),
                ]), required: ["command"]) { a in
            let b = try scope.bundle(a)
            let (ssh, creds, _) = try guestSSH(b)
            let timeout = Double(a.int("timeout_s") ?? 120)
            let r = try Exec.run(try a.required("command"), ssh: ssh, creds: creds, gui: a.bool("gui") == true,
                                 root: a.bool("root") == true, timeout: timeout)
            var out = r.timedOut ? "timed out after \(Int(timeout)) s (the command may still be running in the VM)" : "exit \(r.status)"
            if !r.stdout.isEmpty { out += "\n--- stdout ---\n" + Self.clip(r.stdout) }
            if !r.stderr.isEmpty { out += "\n--- stderr ---\n" + Self.clip(r.stderr) }
            return MCPToolResult([.text(out)], isError: r.timedOut || r.status == 255)
        }
    }

    var readFile: MCPTool {
        MCPTool(name: "read_file", title: "Read file from VM",
                description: "Read a file inside the VM. Text comes back as text, images as an image; paths are relative to the admin user's home unless absolute.",
                properties: Self.props([
                    "path": Self.string("Path in the VM, e.g. \"Desktop/notes.txt\" or \"/etc/hosts\"."),
                    "max_bytes": Self.number("Refuse files larger than this (default 1000000)."),
                ]), required: ["path"], readOnly: true) { a in
            let (ssh, _, _) = try guestSSH(try scope.bundle(a))
            let path = try a.required("path")
            let limit = a.int("max_bytes") ?? 1_000_000
            let q = Self.guestPath(path)
            let r = try ssh.run("s=$(stat -f %z \(q)) || exit 2; if [ \"$s\" -gt \(limit) ]; then echo \"$s\"; exit 3; fi; base64 -i \(q)", timeout: 60)
            switch r.status {
            case 0: break
            case 3: return .error("\(path) is \(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) bytes (limit \(limit)); read part of it with run_command (head, tail, grep)")
            default: return .error("can't read \(path): \(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            guard let data = Data(base64Encoded: r.stdout, options: .ignoreUnknownCharacters) else { return .error("garbled transfer") }
            let ext = (path as NSString).pathExtension.lowercased()
            if let mime = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp"][ext] {
                return MCPToolResult([.image(data, mime: mime), .text("\(path): \(data.count) bytes")])
            }
            guard let text = String(data: data, encoding: .utf8) else {
                return .error("\(path) is binary (\(data.count) bytes); inspect it with run_command (file, xxd, plutil -p)")
            }
            return .text(text.isEmpty ? "(empty file)" : text)
        }
    }

    var writeFile: MCPTool {
        MCPTool(name: "write_file", title: "Write file in VM",
                description: "Write text to a file inside the VM (creating folders as needed). Replaces the file unless append is true.",
                properties: Self.props([
                    "path": Self.string("Path in the VM, relative to the admin user's home unless absolute."),
                    "content": Self.string("The text to write."),
                    "append": Self.bool("Append instead of replacing."),
                ]), required: ["path", "content"], destructive: true) { a in
            let (ssh, _, _) = try guestSSH(try scope.bundle(a))
            let path = try a.required("path")
            guard let content = a.string("content") else { throw VMacError(.usage, "missing argument \"content\"") }
            let q = Self.guestPath(path)
            let r = try ssh.run("mkdir -p \"$(dirname \(q))\" && cat \(a.bool("append") == true ? ">>" : ">") \(q)", input: Data(content.utf8), timeout: 60)
            guard r.status == 0 else { return .error("can't write \(path): \(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))") }
            return .text("wrote \(content.utf8.count) bytes to \(path)")
        }
    }

    var open: MCPTool {
        MCPTool(name: "open", title: "Open app, file or URL",
                description: "Open an app by name (\"TextEdit\", \"Safari\"), a file path or a URL in the VM's desktop session.",
                properties: Self.props(["target": Self.string("App name, path or URL.")], shot: false), required: ["target"]) { a in
            let b = try scope.bundle(a)
            let (ssh, creds, _) = try guestSSH(b)
            let t = try a.required("target")
            let line: String
            if t.contains("://") || t.hasPrefix("mailto:") { line = "open \(Exec.shellQuote(t))" }               // URL
            else if t.hasPrefix("/") || t.hasPrefix("~") { line = "open \(Self.guestPath(t))" }                // file or folder
            else { line = "open -a \(Exec.shellQuote(t))" }                                                  // app name
            let r = try Exec.run(line, ssh: ssh, creds: creds, gui: true, root: false, timeout: 60)
            guard r.status == 0 else { return .error("open failed: \(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))") }
            return .text("opened \(t); it may take a moment to appear (wait_for or screenshot)")
        }
    }

    var clipboardGet: MCPTool {
        MCPTool(name: "clipboard_get", title: "Read VM clipboard", description: "Return the text on the VM's clipboard.",
                properties: Self.vm, readOnly: true) { a in
            let (ssh, _, _) = try guestSSH(try scope.bundle(a))
            let r = try ssh.run("LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 pbpaste", timeout: 30)
            guard r.status == 0 else { return .error(r.stderr) }
            return .text(r.stdout.isEmpty ? "(clipboard is empty)" : r.stdout)
        }
    }

    var clipboardSet: MCPTool {
        MCPTool(name: "clipboard_set", title: "Set VM clipboard", description: "Put text on the VM's clipboard (then press_keys cmd+v to paste).",
                properties: Self.props(["text": Self.string("The text.")]), required: ["text"]) { a in
            let (ssh, _, _) = try guestSSH(try scope.bundle(a))
            guard let text = a.string("text") else { throw VMacError(.usage, "missing argument \"text\"") }
            let r = try ssh.run("LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 pbcopy", input: Data(text.utf8), timeout: 30)
            guard r.status == 0 else { return .error(r.stderr) }
            return .text("clipboard set (\(text.count) characters)")
        }
    }

    // MARK: formatting

    static func regionString(_ a: MCPArgs) throws -> String? {
        guard let v = a.raw["region"] else { return nil }
        if let s = v.string { return s }
        guard let arr = v.array?.compactMap(\.double), arr.count == 4 else {
            throw VMacError(.usage, "region must be [x, y, width, height]")
        }
        return arr.map { String(Int($0.rounded())) }.joined(separator: ",")
    }

    static func describe(_ info: ShotInfo?, name: String, region: Bool) -> String {
        guard let i = info else { return "screenshot of \(name)" }
        if region {
            return "\(i.width)×\(i.height) image of a region of \(name)'s screen. Clicks still use full-screenshot pixels: " +
                "a point (px, py) in this image is at (x + px·width/\(i.width), y + py·height/\(i.height)) using the region you asked for"
        }
        return "\(i.width)×\(i.height) screenshot of \(name) (guest \(i.frameWidth)×\(i.frameHeight)); click coordinates are this image's pixels"
    }

    static func line(_ t: TextItem) -> String {
        "\(t.text)  @ \(Int(t.centerX.rounded())),\(Int(t.centerY.rounded()))"
    }

    static func withShot(_ msg: String, _ b64: String?, _ shot: ShotInfo?) -> MCPToolResult {
        guard let b64, let data = Data(base64Encoded: b64) else { return .text(msg) }
        return MCPToolResult([.text(msg), .image(data, mime: shot?.format == "png" ? "image/png" : "image/jpeg")])
    }

    static func inputResult(_ reply: ControlClient.Reply) throws -> MCPToolResult {
        let r = try reply.check().decode(InputReply.self)
        return withShot(r.message ?? "ok", r.screenshot, r.shot)
    }

    /// Long output keeps its head and tail.
    static func clip(_ s: String, limit: Int = 20_000) -> String {
        guard s.count > limit else { return s }
        let head = s.prefix(limit * 3 / 4), tail = s.suffix(limit / 4)
        return head + "\n… [\(s.count - limit) characters cut] …\n" + tail
    }

    /// A guest path for the shell: quoted, with a leading ~ expanded by the guest's shell.
    static func guestPath(_ p: String) -> String {
        if p == "~" { return "\"$HOME\"" }
        if p.hasPrefix("~/") { return "\"$HOME\"/" + Exec.shellQuote(String(p.dropFirst(2))) }
        return Exec.shellQuote(p)
    }
}
