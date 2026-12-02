import ArgumentParser
import Foundation
import VMacCore

// `vmac screen …` and `vmac input …` (PLAN.md §6): thin clients of the host's control socket.

/// The running VM's control client, with a clear error when it isn't running.
func runningClient(_ globals: Globals) throws -> (ControlClient, VMBundle) {
    let b = try globals.bundle()
    guard b.runningPID != nil else {
        throw VMacError(.wrongState, "\((try? b.loadConfig().name) ?? "the VM") isn't running", hint: "vmac start --vm \(b.root.path)")
    }
    return (ControlClient(bundle: b), b)
}

/// "500ms", "2s", "1.5m" or a plain number of seconds → milliseconds.
func parseDurationMs(_ s: String) throws -> Int {
    let t = s.trimmingCharacters(in: .whitespaces).lowercased()
    let units: [(String, Double)] = [("ms", 1), ("s", 1000), ("m", 60_000)]
    for (u, f) in units where t.hasSuffix(u) {
        if let v = Double(t.dropLast(u.count)), v >= 0 { return Int(v * f) }
    }
    if let v = Double(t), v >= 0 { return Int(v * 1000) }
    throw VMacError(.usage, "bad duration \"\(s)\"", hint: "e.g. 500ms, 2s, 1m")
}

extension CoordSpace: ExpressibleByArgument {}
extension ImageFormat: ExpressibleByArgument {}

func query(_ items: [String: String?]) -> String {
    let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?"))
    let parts = items.compactMap { k, v in v.map { "\(k)=\($0.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0)" } }.sorted()
    return parts.isEmpty ? "" : "?" + parts.joined(separator: "&")
}

/// Writes a screenshot returned inline (base64) by an input or wait call.
func saveInlineShot(_ b64: String?, to path: String?) throws {
    guard let path else { return }
    guard let b64, let data = Data(base64Encoded: b64) else { throw VMacError(.io, "the VM returned no screenshot") }
    try data.write(to: URL(fileURLWithPath: path))
}

// MARK: screen

struct ScreenCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "screen",
        abstract: "Look at a running VM's screen: screenshots, text (OCR), waiting for changes.",
        discussion: """
        Coordinates default to "shot" space: pixels of the screenshots vmac hands out (1280 px wide unless
        you ask for another size; the last screenshot taken sets the scale). Use --space px for the guest's
        own framebuffer pixels or --space norm for 0…1.
        """,
        subcommands: [Shot.self, Size.self, Text.self, Find.self, Wait.self]
    )

    struct Shot: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Save a screenshot.")
        @Option(name: .shortAndLong, help: "Output file, or - for stdout (default: ./<vm>-screen.<ext>).") var output: String?
        @Option(name: .long, help: "png or jpeg (default jpeg).") var format: ImageFormat?
        @Option(name: .long, help: "Downscale to at most this many pixels wide (default 1280).") var maxWidth: Int?
        @Flag(name: .long, help: "Full resolution (same as --max-width 0).") var full = false
        @Option(name: .long, help: "JPEG quality 1–100 (default 80).") var quality: Int?
        @Option(name: .long, help: "Only this part of the screen: x,y,width,height (in --space units).") var region: String?
        @Option(name: .long, help: "Space for --region: shot, px or norm.") var space: CoordSpace?
        @OptionGroup var globals: Globals

        func run() async throws {
            try await handle(json: globals.json) {
                let (client, b) = try runningClient(globals)
                let q = query(["format": format?.rawValue, "maxWidth": full ? "0" : maxWidth.map(String.init),
                               "quality": quality.map(String.init), "region": region, "space": space?.rawValue])
                let r = try client.get("/v1/screen" + q, timeout: 30).check()
                let info = ShotInfo(headers: r.headers)
                let ext = info?.format == "png" ? "png" : "jpg"
                if output == "-" { FileHandle.standardOutput.write(r.body); return }
                let path = output ?? "\((try? b.loadConfig().name) ?? "vm")-screen.\(ext)"
                try r.body.write(to: URL(fileURLWithPath: path))
                if globals.json {
                    struct Out: Encodable { var path: String; var shot: ShotInfo? }
                    Output.json(Out(path: path, shot: info))
                } else if let i = info {
                    print("\(path)  \(i.width)×\(i.height) (guest \(i.frameWidth)×\(i.frameHeight), scale \(String(format: "%.3f", i.scale)))")
                } else {
                    print(path)
                }
            }
        }
    }

    struct Size: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show the guest screen size in each coordinate space.")
        @OptionGroup var globals: Globals
        func run() async throws {
            try await handle(json: globals.json) {
                let s = try runningClient(globals).0.get("/v1/screen/size").check().decode(ScreenSize.self)
                if globals.json { Output.json(s); return }
                print("framebuffer  \(s.frameWidth)×\(s.frameHeight) px" + (s.pointsWidth.map { " (\($0)×\(s.pointsHeight ?? 0) points)" } ?? ""))
                print("shot space   \(s.shotWidth)×\(s.shotHeight) (scale \(String(format: "%.3f", s.shotScale)))")
            }
        }
    }

    struct Text: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Read the text on screen (on-device OCR).")
        @Option(name: .long, help: "Only this part of the screen: x,y,width,height.") var region: String?
        @Option(name: .long, help: "Space for --region and the reported boxes: shot, px or norm.") var space: CoordSpace?
        @Flag(name: .long, help: "Print each line's position too.") var boxes = false
        @OptionGroup var globals: Globals
        func run() async throws {
            try await handle(json: globals.json) {
                let r = try runningClient(globals).0.get("/v1/screen/text" + query(["region": region, "space": space?.rawValue]), timeout: 60)
                    .check().decode(TextReply.self)
                if globals.json { Output.json(r); return }
                for i in r.items {
                    print(boxes ? "\(Int(i.centerX.rounded()))\t\(Int(i.centerY.rounded()))\t\(i.text)" : i.text)
                }
            }
        }
    }

    struct Find: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Find text on screen and print where it is (center x, y).",
            discussion: "Exits with status 2 when the text isn't on screen. Example: vmac input click $(vmac screen find Continue)")
        @Argument(help: "Text to look for (case-insensitive).") var text: String
        @Flag(name: .long, help: "Print every match, not just the best one.") var all = false
        @Option(name: .long, help: "Space for the reported position: shot, px or norm.") var space: CoordSpace?
        @OptionGroup var globals: Globals
        func run() async throws {
            try await handle(json: globals.json) {
                let r = try runningClient(globals).0.get("/v1/screen/find" + query(["text": text, "space": space?.rawValue]), timeout: 60)
                    .check().decode(TextReply.self)
                if globals.json { Output.json(r); if r.items.isEmpty { throw ExitCode(VMacError.Kind.notFound.rawValue) }; return }
                guard !r.items.isEmpty else { throw VMacError(.notFound, "\"\(text)\" isn't on screen") }
                let fmt: (Double) -> String = { space == .norm ? String(format: "%.4f", $0) : String(Int($0.rounded())) }
                for i in all ? r.items : [r.items[0]] {
                    print(all ? "\(fmt(i.centerX)) \(fmt(i.centerY))\t\(i.text)" : "\(fmt(i.centerX)) \(fmt(i.centerY))")
                }
            }
        }
    }

    struct Wait: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Wait until text appears or disappears, or the screen changes or settles.",
            discussion: "Exits with status 5 on timeout.")
        @Option(name: .long, help: "Wait until this text is on screen.") var text: String?
        @Option(name: .long, help: "Wait until this text is gone.") var gone: String?
        @Option(name: .long, help: "Wait until the screen hasn't changed for this long (e.g. 1s).") var stable: String?
        @Flag(name: .long, help: "Wait until the screen changes.") var change = false
        @Flag(name: .long, help: "Wait until the guest desktop is up (past the boot screen) and settled.") var desktop = false
        @Option(name: .long, help: "Give up after this long (default 30s).") var timeout: String = "30s"
        @Option(name: .long, help: "Save a screenshot here when done.") var screenshot: String?
        @OptionGroup var globals: Globals
        func run() async throws {
            try await handle(json: globals.json) {
                let ms = try parseDurationMs(timeout)
                let req = WaitRequest(text: text, gone: gone, stableMs: try stable.map(parseDurationMs), change: change ? true : nil,
                                      desktop: desktop ? true : nil,
                                      timeoutMs: ms, screenshotAfter: screenshot != nil ? true : nil)
                let r = try runningClient(globals).0.post("/v1/screen/wait", req, timeout: ms / 1000 + 60).check().decode(WaitReply.self)
                try saveInlineShot(r.screenshot, to: screenshot)
                if globals.json { var o = r; o.screenshot = nil; Output.json(o); return }
                if let m = r.match { print("\(Int(m.centerX.rounded())) \(Int(m.centerY.rounded()))\t(after \(r.waitedMs) ms)") }
                else { print("ok (after \(r.waitedMs) ms)") }
            }
        }
    }
}

// MARK: input

/// Options shared by input commands.
struct InputOptions: ParsableArguments {
    @Option(name: .long, help: "Coordinate space: shot (default), px or norm.") var space: CoordSpace?
    @Option(name: .long, help: "Save a screenshot taken just after the action.") var screenshot: String?
    @OptionGroup var globals: Globals

    var after: Bool? { screenshot != nil ? true : nil }

    func send<T: Encodable>(_ path: String, _ body: T, timeout: Int = 60) async throws {
        let r = try runningClient(globals).0.post(path, body, timeout: timeout).check().decode(InputReply.self)
        try saveInlineShot(r.screenshot, to: screenshot)
        if globals.json { var o = r; o.screenshot = nil; Output.json(o) }
    }
}

struct InputCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "input",
        abstract: "Control a running VM's mouse and keyboard.",
        discussion: """
        Coordinates are in "shot" space by default: the pixels of vmac's screenshots (see `vmac screen`).
        Refused with status 8 when the user has locked agents out (`vmac input-mode user`).
        """,
        subcommands: [Click.self, Move.self, Down.self, Up.self, Drag.self, Scroll.self, TypeText.self, Key.self, Batch.self]
    )

    struct Click: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Click at x y.")
        @Argument(help: "Horizontal position (screenshot pixels unless --space says otherwise).") var x: Double
        @Argument(help: "Vertical position.") var y: Double
        @Flag(name: .long, help: "Right click.") var right = false
        @Flag(name: .long, help: "Middle click.") var middle = false
        @Flag(name: .long, help: "Double click.") var double = false
        @Flag(name: .long, help: "Triple click.") var triple = false
        @Option(name: .long, help: "Modifiers to hold, e.g. cmd or cmd,shift.") var mods: String?
        @OptionGroup var opts: InputOptions
        func run() async throws {
            try await handle(json: opts.globals.json) {
                let req = PointerRequest(action: .click, x: x, y: y, button: right ? .right : middle ? .middle : .left,
                                         count: triple ? 3 : double ? 2 : 1, space: opts.space,
                                         modifiers: mods.map { $0.split(separator: ",").map(String.init) }, screenshotAfter: opts.after)
                try await opts.send("/v1/input/pointer", req)
            }
        }
    }

    struct Move: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Move the pointer to x y.")
        @Argument(help: "Horizontal position (screenshot pixels unless --space says otherwise).") var x: Double
        @Argument(help: "Vertical position.") var y: Double
        @OptionGroup var opts: InputOptions
        func run() async throws {
            try await handle(json: opts.globals.json) {
                try await opts.send("/v1/input/pointer", PointerRequest(action: .move, x: x, y: y, space: opts.space, screenshotAfter: opts.after))
            }
        }
    }

    struct Down: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Press a mouse button at x y (and keep it held).")
        @Argument(help: "Horizontal position (screenshot pixels unless --space says otherwise).") var x: Double
        @Argument(help: "Vertical position.") var y: Double
        @Flag(name: .long, help: "Right button.") var right = false
        @OptionGroup var opts: InputOptions
        func run() async throws {
            try await handle(json: opts.globals.json) {
                try await opts.send("/v1/input/pointer", PointerRequest(action: .down, x: x, y: y, button: right ? .right : .left, space: opts.space, screenshotAfter: opts.after))
            }
        }
    }

    struct Up: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Release a mouse button at x y.")
        @Argument(help: "Horizontal position (screenshot pixels unless --space says otherwise).") var x: Double
        @Argument(help: "Vertical position.") var y: Double
        @Flag(name: .long, help: "Right button.") var right = false
        @OptionGroup var opts: InputOptions
        func run() async throws {
            try await handle(json: opts.globals.json) {
                try await opts.send("/v1/input/pointer", PointerRequest(action: .up, x: x, y: y, button: right ? .right : .left, space: opts.space, screenshotAfter: opts.after))
            }
        }
    }

    struct Drag: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Drag from x1 y1 to x2 y2 with the left button.")
        @Argument(help: "Start x.") var x1: Double
        @Argument(help: "Start y.") var y1: Double
        @Argument(help: "End x.") var x2: Double
        @Argument(help: "End y.") var y2: Double
        @OptionGroup var opts: InputOptions
        func run() async throws {
            try await handle(json: opts.globals.json) {
                try await opts.send("/v1/input/pointer", PointerRequest(action: .drag, x: x1, y: y1, toX: x2, toY: y2, space: opts.space, screenshotAfter: opts.after))
            }
        }
    }

    struct Scroll: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Scroll by lines (positive --dy shows content further down).",
            discussion: "Example: vmac input scroll 640 400 --dy 10")
        @Argument(help: "Optional x y to scroll at.") var at: [Double] = []
        @Option(name: .long, help: "Lines down (negative: up).") var dy: Double?
        @Option(name: .long, help: "Lines right (negative: left).") var dx: Double?
        @OptionGroup var opts: InputOptions
        func run() async throws {
            try await handle(json: opts.globals.json) {
                guard at.isEmpty || at.count == 2 else { throw VMacError(.usage, "give x y, or no position") }
                try await opts.send("/v1/input/scroll", ScrollRequest(x: at.first, y: at.last, dx: dx, dy: dy, space: opts.space, screenshotAfter: opts.after))
            }
        }
    }

    struct TypeText: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "type",
            abstract: "Type text into the focused app (- reads it from stdin).",
            discussion: "Characters the guest keyboard layout can't produce (emoji, other scripts) are pasted via the guest clipboard.")
        @Argument(help: "Text to type (characters the keyboard can't produce are pasted).") var text: String
        @Option(name: .long, help: "Pause between keystrokes in ms (default 15).") var delay: Int?
        @OptionGroup var opts: InputOptions
        func run() async throws {
            try await handle(json: opts.globals.json) {
                let t = text == "-" ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) : text
                try await opts.send("/v1/input/type", TypeRequest(text: t, delayMs: delay, screenshotAfter: opts.after),
                                    timeout: 60 + t.count / 5)
            }
        }
    }

    struct Key: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Press keys or chords in order, e.g. cmd+space, return, cmd+shift+4.",
            discussion: "Modifiers: cmd, ctrl, opt/alt, shift, fn. Keys: letters, digits, return, tab, space, escape, delete, left/right/up/down, home/end, pageup/pagedown, f1–f20, and names like comma or plus.")
        @Argument(help: "One or more keys or chords.") var keys: [String]
        @OptionGroup var opts: InputOptions
        func run() async throws {
            try await handle(json: opts.globals.json) {
                try await opts.send("/v1/input/key", KeyRequest(keys: keys, screenshotAfter: opts.after))
            }
        }
    }

    struct Batch: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run several input steps from a JSON file (- for stdin) in one go.",
            discussion: """
            Format: {"steps": [{"pointer": {"action": "click", "x": 100, "y": 200}}, {"type": {"text": "hi"}},
            {"key": {"keys": ["return"]}}, {"wait": {"text": "Saved"}}, {"sleepMs": 500}]}
            """)
        @Argument(help: "JSON file, or - for stdin.") var file: String
        @OptionGroup var opts: InputOptions
        func run() async throws {
            try await handle(json: opts.globals.json) {
                let data = file == "-" ? FileHandle.standardInput.readDataToEndOfFile() : try Data(contentsOf: URL(fileURLWithPath: file))
                var req: BatchRequest
                do { req = try JSONDecoder().decode(BatchRequest.self, from: data) } catch {
                    throw VMacError(.usage, "invalid batch JSON: \(error.localizedDescription)")
                }
                if opts.screenshot != nil { req.screenshotAfter = true }
                try await opts.send("/v1/input/batch", req, timeout: 600)
            }
        }
    }
}

// MARK: clipboard / cp

struct ClipboardCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clipboard",
        abstract: "Read or set the guest's clipboard (text).",
        subcommands: [Get.self, Set.self])

    struct Get: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print the guest clipboard.")
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let r = try guestSSH(globals).0.run("LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 pbpaste")
                guard r.status == 0 else { throw VMacError(.guestUnreachable, "pbpaste failed: \(r.stderr)") }
                globals.json ? Output.json(["text": r.stdout]) : FileHandle.standardOutput.write(Data(r.stdout.utf8))
            }
        }
    }

    struct Set: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Set the guest clipboard (- reads stdin).")
        @Argument(help: "Text to put on the guest clipboard.") var text: String
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let t = text == "-" ? FileHandle.standardInput.readDataToEndOfFile() : Data(text.utf8)
                let r = try guestSSH(globals).0.run("LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 pbcopy", input: t)
                guard r.status == 0 else { throw VMacError(.guestUnreachable, "pbcopy failed: \(r.stderr)") }
                if globals.json { Output.json(["ok": true]) }
            }
        }
    }
}

struct Cp: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Copy a file into or out of the VM (prefix guest paths with vm:).",
        discussion: "Examples: vmac cp notes.txt vm:Desktop/notes.txt   vmac cp vm:/tmp/out.log .")
    @Argument(help: "What to copy: a host path, or vm:PATH for a guest path.") var source: String
    @Argument(help: "Where to: vm:PATH (relative paths start in the guest home) or a host path.") var destination: String
    @OptionGroup var globals: Globals

    func run() throws {
        try runSync(json: globals.json) {
            let fromVM = source.hasPrefix("vm:"), toVM = destination.hasPrefix("vm:")
            guard fromVM != toVM else { throw VMacError(.usage, "exactly one side must be a guest path (vm:PATH)") }
            let ssh = try guestSSH(globals).0
            if toVM {
                let local = URL(fileURLWithPath: source)
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: local.path, isDirectory: &isDir), !isDir.boolValue else {
                    throw VMacError(.notFound, "\(source) isn't a file (folders aren't supported yet)")
                }
                var remote = String(destination.dropFirst(3))
                if remote.isEmpty || remote.hasSuffix("/") { remote += local.lastPathComponent }
                let q = Exec.shellQuote(remote)
                let r = try ssh.run("if [ -d \(q) ]; then cat > \(q)/\(Exec.shellQuote(local.lastPathComponent)); else cat > \(q); fi",
                                    input: try Data(contentsOf: local))
                guard r.status == 0 else { throw VMacError(.io, "copy failed: \(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))") }
                if globals.json { Output.json(["ok": true]) }
            } else {
                let remote = String(source.dropFirst(3))
                guard !remote.isEmpty else { throw VMacError(.usage, "missing guest path after vm:") }
                var local = URL(fileURLWithPath: destination)
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: local.path, isDirectory: &isDir), isDir.boolValue {
                    local.appendPathComponent((remote as NSString).lastPathComponent)
                }
                // base64 keeps binary files intact through the text-based Shell.run.
                let r = try ssh.run("base64 -i \(Exec.shellQuote(remote))")
                guard r.status == 0 else { throw VMacError(.notFound, "can't read vm:\(remote): \(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))") }
                guard let data = Data(base64Encoded: r.stdout, options: .ignoreUnknownCharacters) else { throw VMacError(.io, "garbled transfer") }
                try data.write(to: local)
                if globals.json { Output.json(["path": local.path]) } else { print(local.path) }
            }
        }
    }
}
