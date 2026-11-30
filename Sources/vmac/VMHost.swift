import AppKit
import Foundation
import Virtualization
import VMacCore

/// The long-lived process that owns a running VM (PLAN.md §2). Started detached by `vmac start`, or in
/// place with `vmac start --foreground`. Controlled through its unix socket (<vm>/.vmac/control.sock);
/// signals still work as a fallback: SIGTERM/SIGINT graceful stop, SIGUSR1 force stop, SIGUSR2 suspend.
@MainActor
final class VMHost: NSObject, NSWindowDelegate {
    let bundle: VMBundle
    let cfg: VMConfig
    let initialMode: WindowMode
    let recovery: Bool
    let hasGUI: Bool
    var runner: VMRunner!
    var server: ControlServer?
    var storageGuard: StorageGuard!
    var lastHealth: [DriveHealth] = []

    var window: NSWindow?
    var vmView: VZVirtualMachineView?
    var escapeMonitor: Any?
    var signalSources: [DispatchSourceSignal] = []

    private(set) var state = "starting"
    var pausedReason: String?
    var stopping = false
    var startedAt = Date()
    var restoredFromSuspend = false
    var warnedLow = Set<String>()

    init(bundle: VMBundle, mode: WindowMode, recovery: Bool, hasGUI: Bool) throws {
        self.bundle = bundle
        self.cfg = try bundle.loadConfig()
        self.initialMode = mode
        self.recovery = recovery
        self.hasGUI = hasGUI
    }

    // MARK: lifecycle

    /// Starts the VM, the control socket and (if asked) the window. Runs in a task on a main thread whose
    /// run loop is already running (see HostEntry); never blocks the main thread itself.
    func start() async throws {
        guard bundle.isInstalled else { throw VMacError(.wrongState, "\(cfg.name) was never installed; recreate it with `vmac create`") }
        if let pid = bundle.runningPID, pid != getpid() { throw VMacError(.wrongState, "\(cfg.name) is already running (pid \(pid))") }
        if RunningVMs.count() >= Caps.maxRunningVMs {
            throw VMacError(.capExceeded, "macOS allows at most \(Caps.maxRunningVMs) macOS VMs running at once", hint: "stop one with `vmac stop --vm <name>`")
        }
        if initialMode != .headless && cfg.graphics == .none {
            throw VMacError(.usage, "this VM has graphics: none, so it can't show a window")
        }

        let drives = DriveScanner.scan()
        let configuration = try MachineBuilder.build(bundle, config: cfg, drives: drives)
        runner = VMRunner(bundle: bundle, configuration: configuration)
        storageGuard = StorageGuard(bundle: bundle, config: cfg, drives: drives)
        lastHealth = storageGuard.check()
        if let why = StorageGuard.pauseReason(lastHealth) { throw VMacError(.storage, "won't start: \(why.replacingOccurrences(of: "storage: ", with: ""))") }

        try "\(getpid())\n".write(to: bundle.pidURL, atomically: true, encoding: .utf8)
        setState("starting")
        installSignalHandlers()

        do {
            try await bootOrRestore()
        } catch {
            setState("error: \(error)")
            cleanup()
            throw error
        }
        startedAt = Date()
        setState("running")
        try startControlServer()
        log("\(cfg.name) running (\(initialMode.rawValue), \(cfg.cpu) CPU, \(cfg.memory) RAM\(restoredFromSuspend ? ", resumed from suspend" : ""))")

        Task { @MainActor in
            await runner.waitUntilStopped()
            let err = runner.stopError
            if state != "suspended" {
                log(err.map { "VM stopped with error: \($0.localizedDescription)" } ?? "VM stopped")
                setState(err.map { "error: \($0.localizedDescription)" } ?? "stopped")
            }
            cleanup()
            exit(err == nil ? 0 : 1)
        }
        Task { @MainActor in await guardLoop() }

        if initialMode != .headless { showWindow(fullscreen: initialMode == .fullscreen) }
    }

    /// Resumes a suspended VM if a saved state exists; otherwise boots normally.
    func bootOrRestore() async throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: bundle.stateURL.path), !recovery {
            do {
                try await runner.restoreState(from: bundle.stateURL)
                restoredFromSuspend = true
                try? fm.removeItem(at: bundle.stateURL)
                return
            } catch {
                // A changed config (CPU, memory, …) or a host update can invalidate the file: cold boot instead.
                log("warning: \(error.localizedDescription); booting normally (unsaved work in the suspended session is lost)")
                try? fm.removeItem(at: bundle.stateURL)
                runner = VMRunner(bundle: bundle, configuration: try MachineBuilder.build(bundle, config: cfg, drives: DriveScanner.scan()))
            }
        }
        try await runner.start(recovery: recovery)
    }

    func gracefulStop() async {
        guard !stopping else { return }
        stopping = true
        setState("stopping")
        log("stopping \(cfg.name)…")
        if runner.vm.state == .paused { try? await runner.resume() } // a paused guest can't shut down
        var asked = false
        if cfg.network.mode == .nat, let ip = GuestNet.ipAddress(forMAC: cfg.network.mac),
           let creds = try? Credentials.load(bundle) {
            let ssh = GuestSSH(bundle: bundle, host: ip, username: creds.username)
            let pw = creds.password
            asked = await Task.detached {
                (try? ssh.run("sudo -S -p '' shutdown -h now", input: Data((pw + "\n").utf8)))?.status == 0
            }.value
        }
        if !asked { asked = runner.requestStop() }
        if !(await runner.waitUntilStopped(timeout: asked ? 90 : 5)) {
            log("guest didn't shut down in time; forcing stop")
            await runner.forceStop()
        }
    }

    func forceStop() async {
        setState("stopping")
        log("force stopping \(cfg.name)")
        await runner.forceStop()
    }

    func pause(reason: String) async throws {
        try await runner.pause()
        pausedReason = reason
        setState("paused")
        log("paused (\(reason))")
    }

    func resume() async throws {
        try await runner.resume()
        pausedReason = nil
        setState("running")
        log("resumed")
    }

    /// Saves the machine state to disk and quits; the next `vmac start` continues where it left off.
    func suspend() async throws {
        guard !stopping else { throw VMacError(.wrongState, "already stopping") }
        stopping = true
        setState("suspending")
        log("suspending \(cfg.name)…")
        do { try await runner.saveState(to: bundle.stateURL) } catch {
            stopping = false
            if runner.vm.state == .paused { try? await runner.resume() }
            setState("running")
            throw error
        }
        setState("suspended")
        log("suspended to \(bundle.stateURL.lastPathComponent)")
        await runner.forceStop() // state is saved; the stop watcher exits the process
    }

    // MARK: storage guard

    func guardLoop() async {
        while true {
            try? await Task.sleep(for: .seconds(10))
            guard !stopping else { return }
            let g = storageGuard!
            let health = await Task.detached { g.check() }.value
            lastHealth = health
            for h in health where h.level == .low && !warnedLow.contains(h.drive) {
                warnedLow.insert(h.drive)
                log("warning: \(h.drive) is low on space (\(h.free) free); the VM will pause below \(StorageGuard.critical)")
            }
            if state == "running", let why = StorageGuard.pauseReason(health) {
                try? await pause(reason: why)
            } else if state == "paused", pausedReason?.hasPrefix("storage:") == true, StorageGuard.canResume(health) {
                log("storage recovered")
                try? await resume()
            }
        }
    }

    // MARK: control socket

    func startControlServer() throws {
        let s = try ControlServer(bundle: bundle) { [weak self] req in
            guard let self else { return .error(VMacError(.wrongState, "shutting down")) }
            return await self.handle(req)
        }
        try s.start()
        server = s
    }

    func handle(_ req: HTTPRequest) async -> HTTPResponse {
        do {
            switch (req.method, req.path) {
            case ("GET", "/v1/status"):
                return .json(status())
            case ("POST", "/v1/power"):
                return try await power(req.json(PowerRequest.self).action)
            case ("POST", "/v1/window"):
                return try window(req.json(WindowRequest.self).mode)
            default:
                return .error(VMacError(.notFound, "no endpoint \(req.method) \(req.path)"))
            }
        } catch let e as VMacError {
            return .error(e)
        } catch {
            return .error(VMacError(.virtualization, error.localizedDescription))
        }
    }

    func status() -> HostStatus {
        HostStatus(name: cfg.name, state: state, pausedReason: pausedReason, mode: currentMode.rawValue,
                   windowVisible: window?.isVisible ?? false, pid: getpid(), startedAt: startedAt,
                   restoredFromSuspend: restoredFromSuspend, ip: GuestNet.ipAddress(forMAC: cfg.network.mac),
                   cpu: cfg.cpu, memory: cfg.memory.description,
                   display: "\(cfg.display.width)x\(cfg.display.height)@\(cfg.display.ppi)", storage: lastHealth)
    }

    func power(_ action: PowerRequest.Action) async throws -> HTTPResponse {
        switch action {
        case .stop:
            Task { await gracefulStop() }
            return .json(OKReply(state: "stopping"), status: 202)
        case .forceStop:
            Task { await forceStop() }
            return .json(OKReply(state: "stopping"), status: 202)
        case .pause:
            guard state == "running" else { throw VMacError(.wrongState, "\(cfg.name) is \(state), not running") }
            try await pause(reason: "user")
            return .json(OKReply(state: state))
        case .resume:
            guard state == "paused" else { throw VMacError(.wrongState, "\(cfg.name) is \(state), not paused") }
            if pausedReason?.hasPrefix("storage:") == true, !StorageGuard.canResume(storageGuard.check()) {
                throw VMacError(.storage, "still paused: \(pausedReason!.dropFirst("storage: ".count))", hint: "free space on that drive (or reconnect it) first")
            }
            try await resume()
            return .json(OKReply(state: state))
        case .suspend:
            guard state == "running" || state == "paused" else { throw VMacError(.wrongState, "\(cfg.name) is \(state)") }
            Task { try? await suspend() }
            return .json(OKReply(state: "suspending"), status: 202)
        }
    }

    // MARK: window

    var currentMode: WindowMode {
        guard let w = window, w.isVisible else { return .headless }
        return w.styleMask.contains(.fullScreen) ? .fullscreen : .window
    }

    func window(_ mode: WindowMode) throws -> HTTPResponse {
        switch mode {
        case .headless:
            hideWindow()
        case .window, .fullscreen:
            guard hasGUI else { throw VMacError(.usage, "this VM was started without a GUI session (e.g. over SSH), so it can't show a window") }
            guard cfg.graphics == .metal else { throw VMacError(.usage, "this VM has graphics: none") }
            showWindow(fullscreen: mode == .fullscreen)
        }
        return .json(OKReply(state: state, message: "window: \(mode.rawValue)"))
    }

    func showWindow(fullscreen: Bool) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        if app.mainMenu == nil || window == nil { app.mainMenu = makeMenu() }
        let w = window ?? makeWindow()
        w.makeKeyAndOrderFront(nil)
        if let v = vmView { w.makeFirstResponder(v) }
        app.activate()
        let isFull = w.styleMask.contains(.fullScreen)
        if fullscreen != isFull { DispatchQueue.main.async { w.toggleFullScreen(nil) } }
    }

    func hideWindow() {
        guard let w = window else { return }
        if w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
        w.orderOut(nil)
        NSApplication.shared.setActivationPolicy(.accessory) // no Dock icon while headless
        log("window hidden; VM keeps running")
    }

    func makeWindow() -> NSWindow {
        let view = VZVirtualMachineView()
        view.virtualMachine = runner.vm
        view.capturesSystemKeys = cfg.window.captureSystemKeys
        view.automaticallyReconfiguresDisplay = cfg.display.autoResize
        vmView = view

        let screen = NSScreen.main
        let scale = screen?.backingScaleFactor ?? 2
        var size = NSSize(width: CGFloat(cfg.display.width) / scale, height: CGFloat(cfg.display.height) / scale)
        if let vis = screen?.visibleFrame.size {
            let f = min(1, min(vis.width * 0.9 / size.width, vis.height * 0.9 / size.height))
            size = NSSize(width: size.width * f, height: size.height * f)
        }
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = "\(cfg.name) — vmac"
        w.contentView = view
        w.delegate = self
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.fullScreenPrimary]
        if !cfg.display.autoResize { w.contentAspectRatio = size }
        w.center()
        window = w

        // ⌃⌥⌘F leaves (or enters) fullscreen; caught before the guest sees it.
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if mods == [.control, .option, .command], e.charactersIgnoringModifiers?.lowercased() == "f" {
                MainActor.assumeIsolated { self?.window?.toggleFullScreen(nil) }
                return nil
            }
            return e
        }
        return w
    }

    func makeMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Stop \(cfg.name)", action: #selector(menuStop), keyEquivalent: "q").target = self
        appMenu.addItem(withTitle: "Force Stop", action: #selector(menuForceStop), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Suspend", action: #selector(menuSuspend), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: "Pause / Resume", action: #selector(menuPauseResume), keyEquivalent: "").target = self
        appItem.submenu = appMenu

        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(withTitle: "Toggle Fullscreen (⌃⌥⌘F)", action: #selector(menuFullscreen), keyEquivalent: "").target = self
        viewMenu.addItem(withTitle: "Capture System Keys", action: #selector(menuCaptureKeys), keyEquivalent: "").target = self
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: "Close Window, Keep Running", action: #selector(menuHide), keyEquivalent: "w").target = self
        viewMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        viewItem.submenu = viewMenu
        return main
    }

    @objc func menuStop() { Task { await gracefulStop() } }
    @objc func menuForceStop() { Task { await forceStop() } }
    @objc func menuSuspend() { Task { try? await suspend() } }
    @objc func menuPauseResume() {
        Task { if state == "paused" { try? await resume() } else if state == "running" { try? await pause(reason: "user") } }
    }
    @objc func menuFullscreen() { window?.toggleFullScreen(nil) }
    @objc func menuHide() { hideWindow() }
    @objc func menuCaptureKeys(_ sender: NSMenuItem) {
        guard let v = vmView else { return }
        v.capturesSystemKeys.toggle()
        sender.state = v.capturesSystemKeys ? .on : .off
    }

    /// The close button stops the VM, as before; ⌘W ("Close Window, Keep Running") hides it instead.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        Task { await gracefulStop() }
        return false
    }

    // Takeover: hide Dock and menu bar, send system shortcuts to the guest.
    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposed: NSApplication.PresentationOptions = []) -> NSApplication.PresentationOptions {
        [.fullScreen, .hideDock, .hideMenuBar]
    }
    func windowDidEnterFullScreen(_ notification: Notification) { vmView?.capturesSystemKeys = true }
    func windowDidExitFullScreen(_ notification: Notification) { vmView?.capturesSystemKeys = cfg.window.captureSystemKeys }

    // MARK: signals and bookkeeping

    func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGUSR1, SIGUSR2, SIGHUP] {
            signal(sig, SIG_IGN)
            guard sig != SIGHUP else { continue } // closing the launching terminal must not stop the VM
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch sig {
                    case SIGUSR1: Task { await self.forceStop() }
                    case SIGUSR2: Task { try? await self.suspend() }
                    case SIGINT where self.stopping: Task { await self.forceStop() }
                    default: Task { await self.gracefulStop() }
                    }
                }
            }
            src.resume()
            signalSources.append(src)
        }
    }

    var stateURL: URL { bundle.dotDir.appendingPathComponent("host.state") }

    func setState(_ s: String) {
        state = s
        try? (s + "\n").write(to: stateURL, atomically: true, encoding: .utf8)
    }

    func cleanup() {
        server?.stop()
        try? FileManager.default.removeItem(at: bundle.pidURL)
    }

    func log(_ s: String) {
        let f = ISO8601DateFormatter()
        print("[\(f.string(from: Date()))] \(s)")
        fflush(stdout)
    }
}

/// Synchronous entry point for `vmac __host <path> [--mode M] [--recovery]`.
///
/// The VM delivers frames and callbacks on the main queue, and AppKit needs its event loop on the main
/// thread. Both only work if the run loop is started from the real main thread, NOT from inside a Swift
/// async task (a nested run loop there can never drain the main queue: black window, dead menus, ignored
/// signals). So this runs before ArgumentParser's async main, starts the VM in a Task, then runs the loop.
@MainActor
enum HostEntry {
    static func main(_ args: [String]) -> Never {
        var path: String?
        var mode = WindowMode.headless
        var recovery = false
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--mode":
                i += 1
                guard i < args.count, let m = WindowMode(rawValue: args[i]) else { fail(VMacError(.usage, "bad --mode")) }
                mode = m
            case "--recovery": recovery = true
            default: path = args[i]
            }
            i += 1
        }
        guard let path else { fail(VMacError(.usage, "usage: vmac __host <path> [--mode headless|window|fullscreen]")) }

        // A GUI login session is needed for windows; over plain SSH there is none.
        let hasGUI = CGSessionCopyCurrentDictionary() != nil
        if mode != .headless && !hasGUI {
            fail(VMacError(.usage, "no GUI session (e.g. over SSH), so no window can be shown", hint: "use --headless"))
        }

        let host: VMHost
        do { host = try VMHost(bundle: VMBundle(root: URL(fileURLWithPath: path)), mode: mode, recovery: recovery, hasGUI: hasGUI) }
        catch { fail(error) }

        if hasGUI {
            // Accessory (no Dock icon) while headless, so `vmac view` can still open a window later.
            NSApplication.shared.setActivationPolicy(mode == .headless ? .accessory : .regular)
        }
        Task { @MainActor in
            do { try await host.start() } catch { fail(error) }
        }
        if hasGUI { NSApplication.shared.run() } else { dispatchMain() }
        exit(0)
    }

    static func fail(_ error: Error) -> Never {
        let e = error as? VMacError ?? VMacError(.virtualization, "\(error)")
        FileHandle.standardError.write(Data("error: \(e.message)\n".utf8))
        if let h = e.hint { FileHandle.standardError.write(Data("hint: \(h)\n".utf8)) }
        exit(e.exitCode)
    }
}
