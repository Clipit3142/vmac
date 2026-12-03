import ArgumentParser
import Foundation
import VMacCore

// MARK: start / restart

struct Start: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Start a VM (in the background unless --foreground). Resumes a suspended VM where it left off.")

    @Flag(name: .long, help: "Show the VM in a window.") var window = false
    @Flag(name: .long, help: "Fullscreen takeover (⌃⌥⌘F to leave).") var fullscreen = false
    @Flag(name: .long, help: "No window (default unless the config says otherwise).") var headless = false
    @Flag(name: .long, help: "Boot into macOS Recovery.") var recovery = false
    @Flag(name: .long, help: "Stay attached to this terminal; Ctrl-C stops the VM.") var foreground = false
    @Option(name: .long, help: "Who may send input: shared, api (view-only for you) or user (agents locked out).") var inputMode: InputMode?
    @Flag(name: .long, help: "Same as --input-mode api: watch an agent without bumping it.") var viewOnly = false
    @Option(name: .long, help: "Host screen for the window: external, main, a number or a monitor name (see `vmac view --list-screens`).") var screen: String?
    @Option(name: .long, help: "Return only once the guest is ready: running, ssh or desktop.") var wait: String?
    @Flag(name: .long, help: "Wait for the desktop and print how long each start-up phase took.") var timing = false
    @Flag(name: .long, help: "Throw away a suspended session and boot fresh.") var discardState = false
    @Flag(name: .long, help: "Attach only the boot disk (e.g. when a data disk's drive isn't connected).") var withoutData = false
    @OptionGroup var globals: Globals

    @MainActor
    func run() async throws {
        try await handle(json: globals.json) {
            let t0 = Date()
            var until: StartWait? = timing ? .desktop : nil
            if let w = wait {
                guard let v = StartWait(rawValue: w) else { throw VMacError(.usage, "--wait takes running, ssh or desktop") }
                until = v
            }
            let bundle = try globals.bundle()
            let cfg = try bundle.loadConfig()
            let mode: WindowMode = fullscreen ? .fullscreen : window ? .window : headless ? .headless : cfg.window.default
            if let pid = bundle.runningPID { throw VMacError(.wrongState, "\(cfg.name) is already running (pid \(pid))", hint: mode == .headless ? nil : "show it with `vmac view`") }
            try cfg.storage.requireDrives(cfg.name)
            if discardState { bundle.discardState() }
            if withoutData && bundle.hasSavedState && !cfg.storage.data.isEmpty {
                throw VMacError(.wrongState, "\(cfg.name) is suspended with its data disks attached, so it can't resume without them",
                                hint: "connect the drive, or add --discard-state to boot fresh (unsaved work in the session is lost)")
            }
            if foreground {
                // Become the host process in place: same terminal, Ctrl-C stops the VM.
                try HostLauncher.execInPlace(bundle: bundle, mode: mode, recovery: recovery, inputMode: viewOnly ? .api : inputMode, screen: screen, withoutData: withoutData)
            }
            if let sc = screen { _ = try HostScreens.resolve(sc) }   // a typo errors now, not in the host log
            try await HostLauncher.launch(bundle: bundle, name: cfg.name, mode: mode, recovery: recovery,
                                         inputMode: viewOnly ? .api : inputMode, screen: screen, withoutData: withoutData, json: globals.json)
            guard let until else { return }
            let resumed = (try? ControlClient(bundle: bundle).get("/v1/status").check().decode(HostStatus.self))?.restoredFromSuspend ?? false
            let phases = try await StartupTimer.wait(bundle: bundle, cfg: cfg, since: t0, until: until)
            if timing {
                StartupTimer.record(bundle, phases: phases, resumed: resumed)
                if globals.json { Output.json(Dictionary(uniqueKeysWithValues: phases)) } else { StartupTimer.print(phases, resumed: resumed) }
            } else if !globals.json {
                print("\(cfg.name) is ready (\(until.rawValue), \(String(format: "%.1f", phases.last!.1)) s)")
            }
        }
    }
}

struct Restart: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Shut the VM down cleanly and start it again (same window mode).")
    @Flag(name: .long, help: "Cut power instead of a clean shutdown.") var force = false
    @OptionGroup var globals: Globals

    @MainActor
    func run() async throws {
        try await handle(json: globals.json) {
            let bundle = try globals.bundle()
            let cfg = try bundle.loadConfig()
            try cfg.storage.requireDrives(cfg.name)   // check before stopping it
            var mode = cfg.window.default
            var input: InputMode?
            if bundle.runningPID != nil {
                if let s = try? ControlClient(bundle: bundle).get("/v1/status").check().decode(HostStatus.self) {
                    mode = WindowMode(rawValue: s.mode) ?? mode
                    input = InputMode(rawValue: s.inputMode)
                }
                try await PowerControl.stop(bundle, name: cfg.name, force: force, timeout: 150, quiet: globals.json)
            }
            try await HostLauncher.launch(bundle: bundle, name: cfg.name, mode: mode, recovery: false, inputMode: input, json: globals.json)
        }
    }
}

enum HostLauncher {
    /// Spawns a detached host process and waits until it reports running (or fails).
    @MainActor
    static func launch(bundle: VMBundle, name: String, mode: WindowMode, recovery: Bool, inputMode: InputMode? = nil, screen: String? = nil,
                       withoutData: Bool = false, json: Bool, quiet: Bool = false) async throws {
        // Fail fast with a clear message for the common cases instead of launching a doomed host.
        let cfg = try bundle.loadConfig()
        let drives = DriveScanner.scan()
        for (i, disk) in ([cfg.storage.boot] + (withoutData ? [] : cfg.storage.data)).enumerated() {
            do { _ = try bundle.resolve(disk, drives: drives) } catch let e as VMacError where i > 0 {
                throw VMacError(e.kind, e.message, hint: "connect it, or start with only the boot disk: vmac start --without-data")
            }
        }

        let resuming = bundle.hasSavedState && !recovery
        if resuming && HostSession.isScreenLocked { throw HostSession.lockedResumeError(name) }
        let state = bundle.dotDir.appendingPathComponent("host.state")
        try? FileManager.default.removeItem(at: state)
        let logStart = (try? FileManager.default.attributesOfItem(atPath: bundle.hostLogURL.path)[.size] as? UInt64) ?? 0
        let pid = try spawn(bundle: bundle, mode: mode, recovery: recovery, inputMode: inputMode, screen: screen, withoutData: withoutData)
        if resuming && !json && !quiet { Output.err("resuming suspended session…") }

        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            let s = (try? String(contentsOf: state, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if s == "running" {
                if quiet { return }
                if json { Output.json(["name": name, "pid": "\(pid)", "mode": mode.rawValue, "resumed": "\(resuming)"]) }
                else { print("\(name) \(resuming ? "resumed" : "started") (\(mode.rawValue), pid \(pid)); logs: vmac logs") }
                return
            }
            // Reap the child if it exited; a dead-but-unreaped child still answers kill(pid, 0).
            var status: Int32 = 0
            let exited = waitpid(pid, &status, WNOHANG) == pid
            if s.hasPrefix("error") || exited {
                throw VMacError(.virtualization, "\(name) failed to start: \(newLogLines(bundle, from: logStart))")
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        throw VMacError(.timeout, "\(name) didn't report running within 120s", hint: "see `vmac logs`")
    }

    /// What the host wrote to its log during this launch (its error message, usually).
    static func newLogLines(_ bundle: VMBundle, from offset: UInt64) -> String {
        guard let h = try? FileHandle(forReadingFrom: bundle.hostLogURL) else { return "see `vmac logs`" }
        defer { try? h.close() }
        try? h.seek(toOffset: offset)
        let text = String(decoding: h.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").map { $0.replacingOccurrences(of: "error: ", with: "") }
            .filter { !$0.contains("sandbox_extension") }
        return text.isEmpty ? "see `vmac logs`" : text.suffix(4).joined(separator: "\n")
    }

    /// Re-executes this binary as a detached `vmac __host` process (own session, logs to host.log).
    static func spawn(bundle: VMBundle, mode: WindowMode, recovery: Bool, inputMode: InputMode? = nil, screen: String? = nil, withoutData: Bool = false) throws -> pid_t {
        let args = try hostArgs(bundle: bundle, mode: mode, recovery: recovery, inputMode: inputMode, screen: screen, withoutData: withoutData)
        try FileManager.default.createDirectory(at: bundle.dotDir, withIntermediateDirectories: true)
        let log = bundle.hostLogURL.path
        var fa: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fa)
        defer { posix_spawn_file_actions_destroy(&fa) }
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fa, 1, log, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        posix_spawn_file_actions_adddup2(&fa, 1, 2)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))

        var pid: pid_t = 0
        let cargs = args.map { strdup($0) } + [nil]
        defer { cargs.forEach { free($0) } }
        let rc = posix_spawn(&pid, args[0], &fa, &attr, cargs, environ)
        guard rc == 0 else { throw VMacError(.io, "couldn't start host process: \(String(cString: strerror(rc)))") }
        return pid
    }

    /// Replaces this process with `vmac __host …` (used by --foreground).
    static func execInPlace(bundle: VMBundle, mode: WindowMode, recovery: Bool, inputMode: InputMode? = nil, screen: String? = nil, withoutData: Bool = false) throws -> Never {
        let args = try hostArgs(bundle: bundle, mode: mode, recovery: recovery, inputMode: inputMode, screen: screen, withoutData: withoutData)
        let cargs = args.map { strdup($0) } + [nil]
        execv(args[0], cargs)
        throw VMacError(.io, "couldn't start host process: \(String(cString: strerror(errno)))")
    }

    static func hostArgs(bundle: VMBundle, mode: WindowMode, recovery: Bool, inputMode: InputMode?, screen: String? = nil, withoutData: Bool = false) throws -> [String] {
        // Resolve symlinks (e.g. dist -> ~/Library/Caches/…) so the host runs from the real bundle path.
        guard let raw = Bundle.main.executablePath else { throw VMacError(.io, "can't locate the vmac executable") }
        let exe = URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
        var args = [exe, "__host", bundle.root.path, "--mode", mode.rawValue]
        if recovery { args.append("--recovery") }
        if let m = inputMode { args += ["--input-mode", m.rawValue] }
        if let sc = screen { args += ["--screen", sc] }
        if withoutData { args.append("--without-data") }
        return args
    }
}

// MARK: stop / pause / resume / suspend

enum PowerControl {
    /// Asks the host to act; falls back to a signal if the socket can't be reached.
    static func request(_ bundle: VMBundle, _ action: PowerRequest.Action, fallbackSignal: Int32?) throws -> OKReply? {
        do {
            return try ControlClient(bundle: bundle).post("/v1/power", PowerRequest(action: action), timeout: 60).check().decode(OKReply.self)
        } catch let e as VMacError where e.kind == .wrongState && e.message.hasPrefix("can't reach") {
            guard let sig = fallbackSignal, let pid = bundle.runningPID else { throw e }
            kill(pid, sig)
            return nil
        }
    }

    static func waitForExit(_ bundle: VMBundle, timeout: Int) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(timeout))
        while Date() < deadline {
            if bundle.runningPID == nil { return true }
            try? await Task.sleep(for: .milliseconds(300))
        }
        return false
    }

    /// `vmac stop`: suspends when the VM's stop action says so (unless shutdown/force), else shuts down.
    /// Returns the resulting state ("suspended" or "stopped").
    static func stopPerConfig(_ bundle: VMBundle, name: String, action: StopAction, shutdown: Bool, force: Bool,
                              timeout: Int, quiet: Bool) async throws -> String {
        if action == .suspend && !shutdown && !force {
            try await suspend(bundle, name: name, timeout: max(timeout, 180))
            if !quiet { print("\(name) suspended; `vmac start` resumes it (`vmac stop --shutdown` shuts down instead)") }
            return "suspended"
        }
        try await stop(bundle, name: name, force: force, timeout: timeout, quiet: quiet)
        return "stopped"
    }

    static func suspend(_ bundle: VMBundle, name: String, timeout: Int) async throws {
        guard bundle.runningPID != nil else { throw VMacError(.wrongState, "\(name) isn't running") }
        _ = try request(bundle, .suspend, fallbackSignal: SIGUSR2)
        guard await waitForExit(bundle, timeout: timeout) else {
            throw VMacError(.timeout, "\(name) is still suspending after \(timeout)s", hint: "see `vmac logs`")
        }
        guard bundle.hasSavedState else {
            throw VMacError(.virtualization, "\(name) stopped but no saved state was written", hint: "see `vmac logs`")
        }
    }

    static func stop(_ bundle: VMBundle, name: String, force: Bool, timeout: Int, quiet: Bool) async throws {
        guard bundle.runningPID != nil else { throw VMacError(.wrongState, "\(name) isn't running") }
        _ = try request(bundle, force ? .forceStop : .stop, fallbackSignal: force ? SIGUSR1 : SIGTERM)
        if !force && !quiet {
            // Say what's happening: a clean shutdown can take a while (power is cut after 90 s).
            Output.err("shutting \(name) down… (power is cut after 90 s; `vmac stop --force` does it now)")
        }
        guard await waitForExit(bundle, timeout: timeout) else {
            throw VMacError(.timeout, "\(name) is still running after \(timeout)s", hint: "try `vmac stop --force`")
        }
        if !quiet { print("\(name) stopped") }
    }
}

struct Stop: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Stop a VM: a clean shutdown, or a suspend if performance.stopAction is suspend.",
        discussion: """
        With `performance.stopAction: suspend` (the agent profile), stop saves the session and the next
        `vmac start` resumes it with apps still open. --shutdown always shuts down; --force cuts power.
        """)
    @Flag(name: .long, help: "Stop immediately, like pulling the plug.") var force = false
    @Flag(name: .long, help: "Shut down even if the stop action is suspend.") var shutdown = false
    @Option(name: .long, help: "Seconds to wait.") var timeout: Int = 150
    @OptionGroup var globals: Globals

    func run() async throws {
        try await handle(json: globals.json) {
            let bundle = try globals.bundle()
            let cfg = try? bundle.loadConfig()
            let name = cfg?.name ?? bundle.root.lastPathComponent
            let state = try await PowerControl.stopPerConfig(bundle, name: name, action: cfg?.performance.stopAction ?? .shutdown,
                                                             shutdown: shutdown, force: force, timeout: timeout, quiet: globals.json)
            if globals.json { Output.json(["name": name, "state": state]) }
        }
    }
}

struct Pause: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Freeze the VM in memory (CPU stops; `vmac resume` continues).")
    @OptionGroup var globals: Globals
    func run() async throws {
        try await handle(json: globals.json) {
            let r = try PowerControl.request(try runningBundle(globals), .pause, fallbackSignal: nil)
            globals.json ? Output.json(r) : print("paused")
        }
    }
}

struct Resume: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Continue a paused VM. (A suspended VM resumes with `vmac start`.)")
    @OptionGroup var globals: Globals
    func run() async throws {
        try await handle(json: globals.json) {
            let b = try globals.bundle()
            if b.runningPID == nil, b.hasSavedState {
                throw VMacError(.wrongState, "this VM is suspended, not paused", hint: "`vmac start` resumes it")
            }
            let r = try PowerControl.request(try runningBundle(globals), .resume, fallbackSignal: nil)
            globals.json ? Output.json(r) : print("resumed")
        }
    }
}

struct Suspend: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Save the VM's full state to disk and quit; `vmac start` continues exactly where it left off.",
        discussion: "The saved state is as large as the VM's memory. Changing cpu/memory before starting again discards it.")
    @Option(name: .long, help: "Seconds to wait.") var timeout: Int = 180
    @OptionGroup var globals: Globals
    func run() async throws {
        try await handle(json: globals.json) {
            let b = try runningBundle(globals)
            let name = (try? b.loadConfig().name) ?? "VM"
            try await PowerControl.suspend(b, name: name, timeout: timeout)
            globals.json ? Output.json(["name": name, "state": "suspended"]) : print("\(name) suspended; `vmac start` resumes it")
        }
    }
}

func runningBundle(_ globals: Globals) throws -> VMBundle {
    let b = try globals.bundle()
    guard b.runningPID != nil else {
        throw VMacError(.wrongState, "\((try? b.loadConfig().name) ?? "the VM") isn't running", hint: "vmac start --vm \(b.root.path)")
    }
    return b
}

// MARK: window

struct ViewCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "view",
        abstract: "Show a running VM in a window (or fullscreen).",
        discussion: """
        With an external monitor the VM can own the whole display, like a second computer:
          vmac view --fullscreen --screen external
        (macOS setting "Displays have separate Spaces" must be on, or the other screen goes blank.)
        """)
    @Flag(name: .long, help: "Fullscreen takeover (⌃⌥⌘F to leave).") var fullscreen = false
    @Option(name: .long, help: "Host screen: external, main, a number or a monitor name.") var screen: String?
    @Flag(name: .long, help: "List this Mac's screens and exit.") var listScreens = false
    @OptionGroup var globals: Globals

    @MainActor
    func run() async throws {
        try await handle(json: globals.json) {
            if listScreens {
                let list = HostScreens.list()
                if globals.json { Output.json(list); return }
                Output.table(list.map { ["\($0.index)", $0.name, $0.pixels, $0.builtIn ? "built-in" : "external", $0.main ? "main" : ""] },
                             header: ["#", "NAME", "PIXELS", "KIND", ""])
                return
            }
            if let sc = screen { _ = try HostScreens.resolve(sc) }
            let r = try ControlClient(bundle: try runningBundle(globals))
                .post("/v1/window", WindowRequest(mode: fullscreen ? .fullscreen : .window, screen: screen)).check().decode(OKReply.self)
            globals.json ? Output.json(r) : print((fullscreen ? "fullscreen" : "window shown") + (screen.map { " on screen \($0)" } ?? ""))
        }
    }
}

struct Hide: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Close a running VM's window; it keeps running headless.")
    @OptionGroup var globals: Globals
    func run() async throws {
        try await handle(json: globals.json) {
            let r = try ControlClient(bundle: try runningBundle(globals))
                .post("/v1/window", WindowRequest(mode: .headless)).check().decode(OKReply.self)
            globals.json ? Output.json(r) : print("window hidden; VM keeps running")
        }
    }
}

struct InputModeCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "input-mode",
        abstract: "Show or set who may control a running VM: shared, api (view-only for you) or user (agents locked out).",
        discussion: "⌃⌥⌘I in the VM window toggles view-only. --save also makes the mode the default for future starts.")
    @Argument(help: "shared, api or user (omit to show the current mode).") var mode: InputMode?
    @Flag(name: .long, help: "Also store it in vmac.json as the default.") var save = false
    @OptionGroup var globals: Globals

    func run() async throws {
        try await handle(json: globals.json) {
            let b = try globals.bundle()
            if let m = mode {
                if save {
                    var cfg = try b.loadConfig()
                    cfg.window.inputMode = m
                    try cfg.save(to: b.root)
                }
                if b.runningPID != nil {
                    _ = try ControlClient(bundle: b).post("/v1/input-mode", InputModeRequest(mode: m)).check()
                } else if !save {
                    throw VMacError(.wrongState, "\((try? b.loadConfig().name) ?? "the VM") isn't running", hint: "add --save to set the default for the next start")
                }
                globals.json ? Output.json(["inputMode": m.rawValue]) : print("input: \(m.label)\(save ? " (saved as default)" : "")")
            } else {
                let current: String
                if b.runningPID != nil {
                    current = try ControlClient(bundle: b).get("/v1/status").check().decode(HostStatus.self).inputMode
                } else {
                    current = try b.loadConfig().window.inputMode.rawValue + " (default; not running)"
                }
                globals.json ? Output.json(["inputMode": current]) : print(current)
            }
        }
    }
}

// MARK: status / info / list / logs / delete

struct VMStatus: Encodable {
    var name: String
    var path: String
    var state: String
    var pausedReason: String?
    var mode: String?
    var inputMode: String?
    var pid: Int32?
    var ip: String?
    var uptime: String?
    var cpu: Int
    var memory: String
    var display: String
    var network: String
    var disks: [String]
    var storage: [DriveHealth]?
    var snapshots: [String]
    var overrides: [String]

    static func of(_ b: VMBundle, drives: [Drive]) throws -> VMStatus {
        let c = try b.loadConfig()
        let pid = b.runningPID
        let live = pid != nil ? try? ControlClient(bundle: b).get("/v1/status", timeout: 3).check().decode(HostStatus.self) : nil
        let suspended = b.hasSavedState
        let state: String
        if let l = live { state = l.state }
        else if pid != nil { state = (try? String(contentsOf: b.dotDir.appendingPathComponent("host.state"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "running" }
        else if suspended { state = "suspended" }
        else { state = b.isInstalled ? (b.isProvisioned ? "stopped" : "not set up") : "not installed" }
        let disks = ([c.storage.boot] + c.storage.data).map { d -> String in
            let where_ = (try? b.resolve(d, drives: drives).path) ?? "missing drive \(d.drive)"
            return "\(d.size) \(where_)"
        }
        var uptime: String?
        if let l = live {
            let s = Int(Date().timeIntervalSince(l.startedAt))
            uptime = s >= 3600 ? "\(s / 3600)h\((s % 3600) / 60)m" : "\(s / 60)m\(s % 60)s"
        }
        return VMStatus(name: c.name, path: b.root.path, state: state, pausedReason: live?.pausedReason, mode: live?.mode, inputMode: live?.inputMode,
                        pid: pid, ip: live?.ip ?? (pid != nil ? GuestNet.ipAddress(forMAC: c.network.mac) : nil), uptime: uptime,
                        cpu: c.cpu, memory: c.memory.description, display: "\(c.display.width)x\(c.display.height)@\(c.display.ppi)",
                        network: c.network.mode.rawValue, disks: disks, storage: live?.storage,
                        snapshots: Snapshots(b).list(), overrides: c.overrides.enabled)
    }
}

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show a VM's state, address and resources.")
    @OptionGroup var globals: Globals

    func run() throws {
        try runSync(json: globals.json) {
            let s = try VMStatus.of(try globals.bundle(), drives: DriveScanner.scan())
            if globals.json { Output.json(s); return }
            var head = "\(s.name)  \(s.state)"
            if let r = s.pausedReason { head += " (\(r))" }
            if let m = s.mode { head += "  \(m)" }
            if let i = s.inputMode, i != "shared" { head += "  input: \(i)" }
            if let u = s.uptime { head += "  up \(u)" }
            if let ip = s.ip { head += "  ip \(ip)" }
            if let p = s.pid { head += "  pid \(p)" }
            print(head)
            print("  cpu \(s.cpu)  memory \(s.memory)  display \(s.display)  network \(s.network)")
            for d in s.disks { print("  disk \(d)") }
            for h in s.storage ?? [] where h.level != .ok { print("  ⚠︎ \(h.drive): \(h.level.rawValue) (\(h.free) free)") }
            if !s.snapshots.isEmpty { print("  snapshots: \(s.snapshots.joined(separator: ", "))") }
            if !s.overrides.isEmpty { print("  overrides: \(s.overrides.joined(separator: ", "))") }
        }
    }
}

struct Info: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Print the VM's full configuration (vmac.json).")
    @OptionGroup var globals: Globals
    func run() throws {
        try runSync(json: globals.json) { Output.json(try globals.bundle().loadConfig()) }
    }
}

struct ListCmd: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List VMs (below this folder, plus registered ones unless VMAC_SCOPE=strict).")
    @OptionGroup var globals: JSONOption

    func run() throws {
        try runSync(json: globals.json) {
            let d = Discovery()
            var bundles = d.findBelow(d.cwd)
            if !d.strict {
                for e in Registry.load().live where !bundles.contains(where: { $0.root.path == e.path }) {
                    bundles.append(VMBundle(root: URL(fileURLWithPath: e.path)))
                }
            }
            let drives = DriveScanner.scan()
            let rows = bundles.compactMap { try? VMStatus.of($0, drives: drives) }
            if globals.json { Output.json(rows); return }
            if rows.isEmpty { print("no VMs (create one with `vmac create <name>`)"); return }
            Output.table(rows.map { [$0.name, $0.state, $0.mode ?? "-", "\($0.cpu)", $0.memory, $0.ip ?? "-", $0.path] },
                         header: ["NAME", "STATE", "MODE", "CPU", "MEMORY", "IP", "PATH"])
        }
    }
}

struct Logs: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show the VM host process log.")
    @Flag(name: .shortAndLong, help: "Keep printing new lines.") var follow = false
    @Option(name: [.customShort("n"), .long], help: "Number of lines.") var lines: Int = 40
    @OptionGroup var globals: Globals

    func run() throws {
        try runSync(json: globals.json) {
            let b = try globals.bundle()
            guard FileManager.default.fileExists(atPath: b.hostLogURL.path) else {
                if globals.json { Output.json([LogLine]()) } else { print("no log yet") }
                return
            }
            if globals.json {
                try LogLine.emit(path: b.hostLogURL.path, lines: lines, follow: follow, parse: LogLine.hostLine)
                return
            }
            var args = ["/usr/bin/tail", "-n", "\(lines)"]
            if follow { args.append("-F") }
            args.append(b.hostLogURL.path)
            let cargs = args.map { strdup($0) } + [nil]
            execv(args[0], cargs)
            throw VMacError(.io, "couldn't run tail: \(String(cString: strerror(errno)))")
        }
    }
}

/// A log line as JSON: `vmac logs --json` and `vmac net log --json` (one array, or one object per line with --follow).
struct LogLine: Encodable {
    var time: String
    var kind: String?
    var message: String

    /// "[2026-12-02T07:55:28Z] text"
    static func hostLine(_ l: String) -> LogLine {
        if l.hasPrefix("["), let close = l.firstIndex(of: "]") {
            return LogLine(time: String(l[l.index(after: l.startIndex)..<close]), message: l[l.index(after: close)...].trimmingCharacters(in: .whitespaces))
        }
        return LogLine(time: "", message: l)
    }

    /// "2026-12-02T07:55:06Z allow   tcp …"
    static func netLine(_ l: String) -> LogLine {
        let f = l.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard f.count == 3 else { return LogLine(time: "", message: l) }
        return LogLine(time: String(f[0]), kind: String(f[1]), message: f[2].trimmingCharacters(in: .whitespaces))
    }

    static func emit(path: String, lines: Int, follow: Bool, filter: (LogLine) -> Bool = { _ in true }, parse: (String) -> LogLine) throws {
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        let all = text.split(separator: "\n").map { parse(String($0)) }.filter(filter)
        let last = Array(all.suffix(max(1, lines)))
        guard follow else { Output.json(last); return }
        // JSON lines: one compact object per line, then new lines as they arrive.
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        func put(_ l: LogLine) { if let d = try? enc.encode(l) { print(String(decoding: d, as: UTF8.self)); fflush(stdout) } }
        last.forEach(put)
        guard let h = FileHandle(forReadingAtPath: path) else { return }
        var offset = (try? h.seekToEnd()) ?? 0
        var pending = ""
        while true {
            Thread.sleep(forTimeInterval: 0.5)
            let size = ((try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? NSNumber)?.uint64Value ?? 0
            if size < offset { offset = 0 }   // rotated or truncated
            guard size > offset, let fh = FileHandle(forReadingAtPath: path) else { continue }
            try? fh.seek(toOffset: offset)
            let data = (try? fh.readToEnd()) ?? Data()
            try? fh.close()
            offset += UInt64(data.count)
            pending += String(decoding: data, as: UTF8.self)
            while let nl = pending.firstIndex(of: "\n") {
                let line = parse(String(pending[..<nl]))
                pending = String(pending[pending.index(after: nl)...])
                if filter(line) { put(line) }
            }
        }
    }
}

struct Delete: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Delete a VM's disks, snapshots and settings (other files in its folder are kept).")
    @Flag(name: .long, help: "Don't ask for confirmation.") var yes = false
    @OptionGroup var globals: Globals

    func run() throws {
        try runSync(json: globals.json) {
            let b = try globals.bundle()
            let c = try b.loadConfig()
            guard b.runningPID == nil else { throw VMacError(.wrongState, "stop \(c.name) first") }
            let drives = DriveScanner.scan()
            guard try Output.confirm("Permanently delete VM '\(c.name)' (disks, snapshots, password) at \(b.root.path)? This can't be undone.",
                                     yes: yes, json: globals.json) else { return }
            let fm = FileManager.default
            b.discardState()
            for d in [c.storage.boot] + c.storage.data where d.volumeUUID != nil {
                if let url = try? b.resolve(d, drives: drives) { try? fm.removeItem(at: url.deletingLastPathComponent()) }
                else { Output.err("note: drive '\(d.drive)' isn't connected; its disk image stays there") }
            }
            for u in [b.dotDir, b.configURL, b.credentialsURL] { try? fm.removeItem(at: u) }
            var reg = Registry.load(); reg.unregister(path: b.root.path); try? reg.save()
            let left = (try? fm.contentsOfDirectory(atPath: b.root.path))?.filter { $0 != ".DS_Store" } ?? []
            if left.isEmpty { try? fm.removeItem(at: b.root); Output.done(globals.json, "deleted \(c.name)") }
            else { Output.done(globals.json, "deleted \(c.name); kept \(left.count) other file(s) in \(b.root.path)") }
        }
    }
}

/// Sync counterpart of `handle`.
func runSync(json: Bool = false, _ body: () throws -> Void) throws {
    do { try body() } catch let e as VMacError {
        if json { Output.json(["error": ["code": "\(e.kind)", "message": e.message, "hint": e.hint ?? ""]]) }
        else {
            Output.err("error: \(e.message)")
            if let h = e.hint { Output.err("hint: \(h)") }
        }
        throw ExitCode(e.exitCode)
    }
}
