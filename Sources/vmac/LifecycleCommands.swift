import ArgumentParser
import Foundation
import VMacCore

struct Start: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Start a VM (in the background unless --foreground).")

    @Flag(name: .long, help: "Show the VM in a window.") var window = false
    @Flag(name: .long, help: "Fullscreen takeover (⌃⌥⌘F to leave).") var fullscreen = false
    @Flag(name: .long, help: "No window (default unless the config says otherwise).") var headless = false
    @Flag(name: .long, help: "Boot into macOS Recovery.") var recovery = false
    @Flag(name: .long, help: "Stay attached to this terminal; Ctrl-C stops the VM.") var foreground = false
    @OptionGroup var globals: Globals

    @MainActor
    func run() async throws {
        try await handle(json: globals.json) {
            let bundle = try globals.bundle()
            let cfg = try bundle.loadConfig()
            let mode: WindowMode = fullscreen ? .fullscreen : window ? .window : headless ? .headless : cfg.window.default
            if let pid = bundle.runningPID { throw VMacError(.wrongState, "\(cfg.name) is already running (pid \(pid))") }

            if foreground {
                // Become the host process in place: same terminal, Ctrl-C stops the VM.
                try HostLauncher.execInPlace(bundle: bundle, mode: mode, recovery: recovery)
            }

            let state = bundle.dotDir.appendingPathComponent("host.state")
            try? FileManager.default.removeItem(at: state)
            let pid = try HostLauncher.spawn(bundle: bundle, mode: mode, recovery: recovery)

            // Wait for the host process to report running (or fail).
            let deadline = Date().addingTimeInterval(90)
            while Date() < deadline {
                let s = (try? String(contentsOf: state, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if s == "running" {
                    if globals.json { Output.json(["name": cfg.name, "pid": "\(pid)", "mode": mode.rawValue]) }
                    else { print("\(cfg.name) started (\(mode.rawValue), pid \(pid)); logs: \(bundle.hostLogURL.path)") }
                    return
                }
                if s.hasPrefix("error") || kill(pid, 0) != 0 {
                    let tail = (try? String(contentsOf: bundle.hostLogURL, encoding: .utf8))?
                        .split(separator: "\n").suffix(5).joined(separator: "\n") ?? ""
                    throw VMacError(.virtualization, "\(cfg.name) failed to start\n\(tail)")
                }
                try await Task.sleep(for: .milliseconds(300))
            }
            throw VMacError(.timeout, "\(cfg.name) didn't report running within 90s", hint: "see \(bundle.hostLogURL.path)")
        }
    }
}

enum HostLauncher {
    /// Replaces this process with `vmac __host …` (used by --foreground).
    static func execInPlace(bundle: VMBundle, mode: WindowMode, recovery: Bool) throws -> Never {
        guard let exe = Bundle.main.executablePath else { throw VMacError(.io, "can't locate the vmac executable") }
        var args = [exe, "__host", bundle.root.path, "--mode", mode.rawValue]
        if recovery { args.append("--recovery") }
        let cargs = args.map { strdup($0) } + [nil]
        execv(exe, cargs)
        throw VMacError(.io, "couldn't start host process: \(String(cString: strerror(errno)))")
    }

    /// Re-executes this binary as a detached `vmac __host` process (own session, logs to host.log).
    static func spawn(bundle: VMBundle, mode: WindowMode, recovery: Bool) throws -> pid_t {
        guard let exe = Bundle.main.executablePath else { throw VMacError(.io, "can't locate the vmac executable") }
        var args = [exe, "__host", bundle.root.path, "--mode", mode.rawValue]
        if recovery { args.append("--recovery") }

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
        let rc = posix_spawn(&pid, exe, &fa, &attr, cargs, environ)
        guard rc == 0 else { throw VMacError(.io, "couldn't start host process: \(String(cString: strerror(rc)))") }
        return pid
    }
}

struct Stop: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Shut a VM down (graceful; --force cuts power).")
    @Flag(name: .long, help: "Stop immediately, like pulling the plug.") var force = false
    @Option(name: .long, help: "Seconds to wait.") var timeout: Int = 120
    @OptionGroup var globals: Globals

    func run() async throws {
        try await handle(json: globals.json) {
            let bundle = try globals.bundle()
            let name = (try? bundle.loadConfig().name) ?? bundle.root.lastPathComponent
            guard let pid = bundle.runningPID else { throw VMacError(.wrongState, "\(name) isn't running") }
            kill(pid, force ? SIGUSR1 : SIGTERM)
            let deadline = Date().addingTimeInterval(Double(timeout))
            while Date() < deadline {
                if kill(pid, 0) != 0 { print("\(name) stopped"); return }
                try await Task.sleep(for: .milliseconds(300))
            }
            throw VMacError(.timeout, "\(name) is still running after \(timeout)s", hint: "try `vmac stop --force`")
        }
    }
}

struct VMStatus: Encodable {
    var name: String
    var path: String
    var state: String
    var pid: Int32?
    var ip: String?
    var cpu: Int
    var memory: String
    var display: String
    var network: String
    var disks: [String]
    var snapshots: [String]
    var overrides: [String]

    static func of(_ b: VMBundle, drives: [Drive]) throws -> VMStatus {
        let c = try b.loadConfig()
        let pid = b.runningPID
        let stateFile = (try? String(contentsOf: b.dotDir.appendingPathComponent("host.state"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let state = pid != nil ? (stateFile ?? "running") : (b.isInstalled ? (b.isProvisioned ? "stopped" : "not set up") : "not installed")
        let disks = ([c.storage.boot] + c.storage.data).map { d -> String in
            let where_ = (try? b.resolve(d, drives: drives).path) ?? "missing drive \(d.drive)"
            return "\(d.size) \(where_)"
        }
        return VMStatus(name: c.name, path: b.root.path, state: state, pid: pid, ip: pid != nil ? GuestNet.ipAddress(forMAC: c.network.mac) : nil,
                        cpu: c.cpu, memory: c.memory.description, display: "\(c.display.width)x\(c.display.height)@\(c.display.ppi)",
                        network: c.network.mode.rawValue, disks: disks, snapshots: Snapshots(b).list(), overrides: c.overrides.enabled)
    }
}

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show a VM's state, address and resources.")
    @OptionGroup var globals: Globals

    func run() throws {
        try runSync(json: globals.json) {
            let s = try VMStatus.of(try globals.bundle(), drives: DriveScanner.scan())
            if globals.json { Output.json(s); return }
            print("""
            \(s.name)  \(s.state)\(s.pid.map { "  (pid \($0))" } ?? "")\(s.ip.map { "  ip \($0)" } ?? "")
              cpu \(s.cpu)  memory \(s.memory)  display \(s.display)  network \(s.network)
            """)
            for d in s.disks { print("  disk \(d)") }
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

struct List: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List VMs (below this folder, plus registered ones unless VMAC_SCOPE=strict).")
    @OptionGroup var globals: Globals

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
            Output.table(rows.map { [$0.name, $0.state, "\($0.cpu)", $0.memory, $0.ip ?? "-", $0.path] },
                         header: ["NAME", "STATE", "CPU", "MEMORY", "IP", "PATH"])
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
            if !yes {
                print("Permanently delete VM '\(c.name)' (disks, snapshots, password) at \(b.root.path)? This can't be undone. [y/N] ", terminator: "")
                guard readLine()?.lowercased().hasPrefix("y") == true else { print("cancelled"); return }
            }
            let fm = FileManager.default
            for d in [c.storage.boot] + c.storage.data where d.volumeUUID != nil {
                if let url = try? b.resolve(d, drives: drives) { try? fm.removeItem(at: url.deletingLastPathComponent()) }
                else { Output.err("note: drive '\(d.drive)' isn't connected; its disk image stays there") }
            }
            for u in [b.dotDir, b.configURL, b.credentialsURL] { try? fm.removeItem(at: u) }
            var reg = Registry.load(); reg.unregister(path: b.root.path); try? reg.save()
            let left = (try? fm.contentsOfDirectory(atPath: b.root.path))?.filter { $0 != ".DS_Store" } ?? []
            if left.isEmpty { try? fm.removeItem(at: b.root); print("deleted \(c.name)") }
            else { print("deleted \(c.name); kept \(left.count) other file(s) in \(b.root.path)") }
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
