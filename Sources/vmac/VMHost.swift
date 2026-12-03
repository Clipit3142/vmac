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
    var cfg: VMConfig
    let initialMode: WindowMode
    let recovery: Bool
    let hasGUI: Bool
    var runner: VMRunner!
    var server: ControlServer?
    var storageGuard: StorageGuard!
    var lastHealth: [DriveHealth] = []

    var window: NSWindow?
    var vmView: VZVirtualMachineView?
    var overlay: VMOverlayView?
    var keyMonitor: Any?
    private(set) var inputMode: InputMode
    var inputMenuItems: [InputMode: NSMenuItem] = [:]
    var signalSources: [DispatchSourceSignal] = []

    // Screen and input API (VMHostScreen.swift)
    var captureView: VZVirtualMachineView?
    var captureWindow: NSWindow?
    var lastScreenUse = ContinuousClock.now
    var captureReleaseTask: Task<Void, Never>?
    var shotScale: Double?            // scale of the last screenshot handed out ("shot" space)
    var frameCounter = 0
    var pointerNorm = CGPoint(x: 0.5, y: 0.5)
    var heldButtons = 0
    lazy var keyLayout = KeyLayout.named(cfg.region.keyboardLayouts.first ?? "U.S.")

    // Which host screen the window lives on (HostScreens.resolve), and work to do once fullscreen exits.
    var screenSelector: String
    var afterFullscreenExit: (() -> Void)?
    var screenObserver: Any?

    private(set) var state = "starting"
    var pausedReason: String?
    var stopping = false
    var startedAt = Date()
    var restoredFromSuspend = false
    var warnedLow = Set<String>()

    /// Started with --without-data: only the boot disk is attached (a data disk's drive is missing).
    let withoutData: Bool

    init(bundle: VMBundle, mode: WindowMode, recovery: Bool, hasGUI: Bool, inputMode: InputMode?, screen: String? = nil, withoutData: Bool = false) throws {
        self.bundle = bundle
        var c = try bundle.loadConfig()
        if withoutData { c.storage.data = [] }
        self.cfg = c
        self.withoutData = withoutData
        self.inputMode = inputMode ?? cfg.window.inputMode
        self.screenSelector = screen ?? cfg.window.screen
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
        try cfg.storage.requireDrives(cfg.name)
        if initialMode != .headless && cfg.graphics == .none {
            throw VMacError(.usage, "this VM has graphics: none, so it can't show a window")
        }

        let drives = DriveScanner.scan()
        runner = try VMRunner(bundle: bundle, config: cfg, drives: drives)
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
        for p in runner.networkProblems { log("network: \(p)") }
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
        Task { @MainActor in await runGuestTasks() }

        if initialMode != .headless { showWindow(fullscreen: initialMode == .fullscreen) }
        // headlessFrames auto: the capture view starts on the first screen request (and stops when they do).
        if hasGUI && cfg.graphics == .metal && cfg.performance.headlessFrames == .always { startCapture() }
    }

    /// Resumes a suspended VM if a saved state exists; otherwise boots normally.
    func bootOrRestore() async throws {
        if bundle.hasSavedState, !recovery {
            do {
                try await runner.restoreState(from: bundle.stateURL)
                restoredFromSuspend = true
                bundle.discardState()
                return
            } catch {
                // While the Mac is locked the restore fails although the file is fine: keep it for later.
                if HostSession.isScreenLocked {
                    log("restore failed while the Mac is locked (\(error.localizedDescription)); keeping the saved session")
                    throw HostSession.lockedResumeError(cfg.name)
                }
                // A changed config (CPU, memory, …) or a host update can invalidate the file: cold boot instead.
                log("warning: \(error.localizedDescription); booting normally (unsaved work in the suspended session is lost)")
                bundle.discardState()
                runner = try VMRunner(bundle: bundle, config: cfg, drives: DriveScanner.scan())
            }
        }
        try await runner.start(recovery: recovery)
    }

    func gracefulStop() async {
        guard !stopping else { return }
        stopping = true
        // A drive that vanished under a running VM took the VM's disk with it: the guest can't shut down
        // cleanly (it would hang on I/O), so don't make the user wait for the timeout.
        if state == "paused", pausedReason?.contains("disconnected") == true {
            log("stopping \(cfg.name): its drive was disconnected, so it can't shut down cleanly; cutting power")
            await forceStop()
            return
        }
        setState("stopping")
        log("stopping \(cfg.name)…")
        if runner.vm.state == .paused { try? await runner.resume() } // a paused guest can't shut down
        var asked = false
        if let ssh = guestSSH(), let creds = try? Credentials.load(bundle) {
            let pw = Data((creds.password + "\n").utf8)
            // Detached on the guest side so ssh returns at once instead of riding the dying connection.
            asked = await Task.detached {
                (try? ssh.run("sudo -S -p '' /bin/sh -c 'nohup shutdown -h now >/dev/null 2>&1 &'", input: pw))?.status == 0
            }.value
        }
        if !asked { asked = runner.requestStop() }
        log(asked ? "guest asked to shut down; forcing after \(Int(Self.shutdownTimeout)) s" : "couldn't ask the guest to shut down")
        if !(await runner.waitUntilStopped(timeout: asked ? Self.shutdownTimeout : 5)) {
            log("guest didn't shut down in time; forcing stop")
            await runner.forceStop()
        }
    }

    static let shutdownTimeout: TimeInterval = 90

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
        let target: URL
        do {
            target = try StatePlacement.choose(bundle, cfg: cfg, drives: DriveScanner.scan(bench: StoragePool.load().bench))
        } catch {
            stopping = false
            setState("running")
            throw error
        }
        bundle.discardState()
        do {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await runner.saveState(to: target)
            if target != bundle.defaultStateURL { try target.path.write(to: bundle.stateLocationURL, atomically: true, encoding: .utf8) }
        } catch {
            bundle.discardState()
            stopping = false
            if runner.vm.state == .paused { try? await runner.resume() }
            setState("running")
            throw error
        }
        setState("suspended")
        log("suspended to \(Paths.tildify(target.path))")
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
            if let r = try await screenHandle(req) { return r }
            switch (req.method, req.path) {
            case ("GET", "/v1/status"):
                return .json(status())
            case ("POST", "/v1/power"):
                return try await power(req.json(PowerRequest.self).action)
            case ("POST", "/v1/window"):
                let r = try req.json(WindowRequest.self)
                return try window(r.mode, screen: r.screen)
            case ("POST", "/v1/shares"):
                return try setShares(try req.json(SharesRequest.self).shares)
            case ("GET", "/v1/net"):
                guard let r = runner.router else { throw VMacError(.wrongState, "\(cfg.name) uses network mode \(cfg.network.mode.rawValue), not vmac") }
                return .json(NetReply(status: r.status()))
            case ("POST", "/v1/net"):
                guard let r = runner.router else { throw VMacError(.wrongState, "\(cfg.name) started with network mode \(cfg.network.mode.rawValue); the rules apply when it starts with vmac") }
                let spec = try req.json(NetworkSpec.self)
                let problems = r.apply(spec)
                cfg.network = spec
                return .json(NetReply(status: r.status(), problems: problems))
            case ("POST", "/v1/input-mode"):
                setInputMode(try req.json(InputModeRequest.self).mode)
                return .json(OKReply(state: state, message: "input: \(inputMode.rawValue)"))
            default:
                return .error(VMacError(.notFound, "no endpoint \(req.method) \(req.path)"))
            }
        } catch let e as VMacError {
            return .error(e)
        } catch {
            return .error(VMacError(.virtualization, error.localizedDescription))
        }
    }

    /// Changes the shared folders of the running VM. Only possible if it started with at least one (the
    /// shared-folder device can't be added to a running VM).
    func setShares(_ shares: [ShareSpec]) throws -> HTTPResponse {
        guard let dev = runner.vm.directorySharingDevices.first as? VZVirtioFileSystemDevice else {
            throw VMacError(.wrongState, "\(cfg.name) started without shared folders, so they apply at its next start")
        }
        dev.share = try MachineBuilder.directoryShare(shares)
        log("shared folders now: \(shares.isEmpty ? "none" : shares.map(\.name).joined(separator: ", "))")
        return .json(OKReply(state: state, message: "shared folders updated"))
    }

    /// Runs pending guest steps (GuestTasks) once the guest answers SSH after a fresh boot.
    func runGuestTasks() async {
        let tasks = GuestTasks.load(bundle)
        guard !tasks.isEmpty, !restoredFromSuspend, !recovery, !withoutData, GuestSSH.supported(cfg) else { return }
        log("guest steps pending: \(tasks.names.joined(separator: ", ")); waiting for the guest")
        let deadline = Date().addingTimeInterval(15 * 60)
        while Date() < deadline, state == "running" || state == "paused" {
            if let ssh = guestSSH(), ssh.isUp(), let creds = try? Credentials.load(bundle) {
                let script = tasks.script(cfg)
                let r = await Task.detached { try? ssh.runAsRoot(script: script, password: creds.password) }.value
                guard let r else { try? await Task.sleep(for: .seconds(10)); continue }   // sshd up before accounts: retry
                for line in r.stdout.split(separator: "\n") where line != "done" { log("  guest: \(line)") }
                if r.status == 0 {
                    GuestTasks.clear(bundle)
                    log("guest steps done")
                } else {
                    log("guest steps failed (exit \(r.status)): \(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)); they run again at the next start, or with `vmac config apply`")
                }
                return
            }
            try? await Task.sleep(for: .seconds(5))
        }
        log("guest steps not run: the guest didn't answer SSH; they run at the next start, or with `vmac config apply`")
    }

    func status() -> HostStatus {
        HostStatus(name: cfg.name, state: state, pausedReason: pausedReason, mode: currentMode.rawValue,
                   inputMode: inputMode.rawValue, windowVisible: window?.isVisible ?? false, pid: getpid(), startedAt: startedAt,
                   restoredFromSuspend: restoredFromSuspend, ip: guestIP(),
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

    // MARK: input modes

    func setInputMode(_ mode: InputMode) {
        guard mode != inputMode else { return }
        inputMode = mode
        overlay?.inputMode = mode
        applySystemKeyCapture()
        for (m, item) in inputMenuItems { item.state = m == mode ? .on : .off }
        updateTitle()
        log("input mode: \(mode.label)")
    }

    /// Cmd-Tab etc. go to the guest in fullscreen (or if configured) — but never while the user is view-only.
    func applySystemKeyCapture() {
        guard let v = vmView else { return }
        let full = window?.styleMask.contains(.fullScreen) ?? false
        v.capturesSystemKeys = inputMode.userInputAllowed && (full || cfg.window.captureSystemKeys)
    }

    func updateTitle() {
        window?.title = "\(cfg.name) — vmac" + (inputMode == .shared ? "" : " (\(inputMode.label))")
    }

    /// For the input API: refuse when the user has locked agents out, and light up the indicator.
    func admitAPIInput(at norm: CGPoint?) throws {
        guard inputMode.apiInputAllowed else {
            throw VMacError(.locked, "the user has locked agents out of \(cfg.name) (input mode: user)",
                            hint: "screenshots still work; ask the user to run `vmac input-mode shared`")
        }
        overlay?.noteAgentActivity(at: norm)
    }

    /// Resizes the guest display to the window's current pixel size (one-off).
    func matchGuestToWindow() {
        guard let v = vmView, let w = window, let display = runner.vm.graphicsDevices.first?.displays.first else { return }
        let scale = w.backingScaleFactor
        let size = CGSize(width: (v.bounds.width * scale).rounded(), height: (v.bounds.height * scale).rounded())
        do { try display.reconfigure(sizeInPixels: size) } catch { log("resize failed: \(error.localizedDescription)") }
    }

    /// Puts the guest display back to the configured resolution.
    func restoreGuestResolution() {
        guard let display = runner.vm.graphicsDevices.first?.displays.first else { return }
        vmView?.automaticallyReconfiguresDisplay = false
        let size = CGSize(width: cfg.display.width, height: cfg.display.height)
        do { try display.reconfigure(sizeInPixels: size) } catch { log("resize failed: \(error.localizedDescription)") }
    }

    // MARK: window

    var currentMode: WindowMode {
        guard let w = window, w.isVisible else { return .headless }
        return w.styleMask.contains(.fullScreen) ? .fullscreen : .window
    }

    func window(_ mode: WindowMode, screen: String? = nil) throws -> HTTPResponse {
        if let screen {
            _ = try HostScreens.resolve(screen)      // fail before changing anything
            screenSelector = screen
        }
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

    /// The screen the window should be on (falls back to the main screen if the chosen one is gone).
    var targetScreen: NSScreen? {
        (try? HostScreens.resolve(screenSelector)) ?? NSScreen.screens.first
    }

    func showWindow(fullscreen: Bool) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        if app.mainMenu == nil || window == nil { app.mainMenu = makeMenu() }
        let w = window ?? makeWindow()
        let target = targetScreen
        let isFull = w.styleMask.contains(.fullScreen)
        if let target, w.screen != target, w.isVisible {
            if isFull {
                // Fullscreen is tied to its screen: leave it, move, then come back if asked.
                afterFullscreenExit = { [weak self] in self?.showWindow(fullscreen: fullscreen) }
                w.toggleFullScreen(nil)
                return
            }
            place(w, on: target)
        } else if let target, !w.isVisible {
            place(w, on: target)
        }
        w.makeKeyAndOrderFront(nil)
        if let v = vmView { w.makeFirstResponder(v) }
        app.activate()
        if fullscreen != isFull { DispatchQueue.main.async { w.toggleFullScreen(nil) } }
        watchScreens()
    }

    /// Centers the window on `screen`, shrinking it to fit if needed.
    func place(_ w: NSWindow, on screen: NSScreen) {
        let vis = screen.visibleFrame
        var size = w.frame.size
        let f = min(1, min(vis.width * 0.9 / size.width, vis.height * 0.9 / size.height))
        size = NSSize(width: size.width * f, height: size.height * f)
        w.setFrame(NSRect(x: vis.midX - size.width / 2, y: vis.midY - size.height / 2, width: size.width, height: size.height), display: true)
    }

    /// If the monitor holding the window is unplugged, bring the window back to the main screen.
    func watchScreens() {
        guard screenObserver == nil else { return }
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let w = self.window, w.isVisible else { return }
                if w.screen == nil || !NSScreen.screens.contains(where: { $0 == w.screen }), let main = NSScreen.screens.first {
                    self.log("the window's screen went away; moving it to \(main.localizedName)")
                    self.place(w, on: main)
                }
            }
        }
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

        let screen = targetScreen
        let scale = screen?.backingScaleFactor ?? 2
        var size = NSSize(width: CGFloat(cfg.display.width) / scale, height: CGFloat(cfg.display.height) / scale)
        if let vis = screen?.visibleFrame.size {
            let f = min(1, min(vis.width * 0.9 / size.width, vis.height * 0.9 / size.height))
            size = NSSize(width: size.width * f, height: size.height * f)
        }
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        // The VM view fills the window; the overlay sits on top of it.
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
        let ov = VMOverlayView(frame: container.bounds)
        ov.inputMode = inputMode
        container.addSubview(ov)
        overlay = ov

        w.contentView = container
        w.delegate = self
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.fullScreenPrimary]
        if !cfg.display.autoResize { w.contentAspectRatio = size }
        w.center()
        window = w
        updateTitle()
        applySystemKeyCapture()

        // Host hotkeys are caught before the guest sees them:
        //   ⌃⌥⌘F  toggle fullscreen takeover      ⌃⌥⌘I  toggle view-only (agent has control)
        // In view-only mode every other key aimed at this window is dropped (mouse input is blocked by the overlay).
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] e in
            let isOurs = e.window
            let type = e.type
            let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let key = e.charactersIgnoringModifiers?.lowercased()
            let keep: Bool = MainActor.assumeIsolated {
                guard let self, isOurs === self.window else { return true }
                if type == .keyDown, mods == [.control, .option, .command] {
                    switch key {
                    case "f": self.window?.toggleFullScreen(nil); return false
                    case "i": self.setInputMode(self.inputMode == .api ? .shared : .api); return false
                    case "w": self.hideWindow(); return false
                    case "m": self.window?.miniaturize(nil); return false
                    case "q": Task { await self.gracefulStop() }; return false
                    default: break
                    }
                }
                return self.inputMode.userInputAllowed
            }
            return keep ? e : nil
        }
        return w
    }

    func makeMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        // Host shortcuts are all ⌃⌥⌘-something: plain ⌘ shortcuts (⌘Q, ⌘W, ⌘M, …) belong to the guest.
        appMenu.addItem(hostItem("Stop \(cfg.name)", #selector(menuStop), "q"))
        appMenu.addItem(withTitle: "Force Stop", action: #selector(menuForceStop), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Suspend", action: #selector(menuSuspend), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: "Pause / Resume", action: #selector(menuPauseResume), keyEquivalent: "").target = self
        appItem.submenu = appMenu

        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(hostItem("Toggle Fullscreen", #selector(menuFullscreen), "f"))
        viewMenu.addItem(withTitle: "Capture System Keys", action: #selector(menuCaptureKeys), keyEquivalent: "").target = self
        viewMenu.addItem(withTitle: "Match Guest to Window Size", action: #selector(menuMatchWindow), keyEquivalent: "").target = self
        viewMenu.addItem(withTitle: "Restore Configured Resolution (\(cfg.display.width)×\(cfg.display.height))",
                         action: #selector(menuRestoreResolution), keyEquivalent: "").target = self
        viewMenu.addItem(.separator())
        viewMenu.addItem(hostItem("Close Window, Keep Running", #selector(menuHide), "w"))
        let mini = hostItem("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        mini.target = nil
        viewMenu.addItem(mini)
        viewItem.submenu = viewMenu

        let inputItem = NSMenuItem(); main.addItem(inputItem)
        let inputMenu = NSMenu(title: "Input")
        let titles: [(InputMode, String)] = [
            (.shared, "Shared (you and agents)"),
            (.api, "View Only — Agent Has Control"),
            (.user, "Lock Agents Out"),
        ]
        inputMenuItems = [:]
        for (mode, title) in titles {
            let item = inputMenu.addItem(withTitle: title, action: #selector(menuInputMode), keyEquivalent: mode == .api ? "i" : "")
            item.keyEquivalentModifierMask = Self.hostModifiers
            item.target = self
            item.representedObject = mode.rawValue
            item.state = mode == inputMode ? .on : .off
            inputMenuItems[mode] = item
        }
        inputItem.submenu = inputMenu
        return main
    }

    static let hostModifiers: NSEvent.ModifierFlags = [.control, .option, .command]

    /// A menu item with a ⌃⌥⌘ shortcut (shown in the menu; the key monitor handles F and I itself).
    func hostItem(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = Self.hostModifiers
        item.target = self
        return item
    }

    @objc func menuInputMode(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let m = InputMode(rawValue: raw) { setInputMode(m) }
    }
    @objc func menuMatchWindow() {
        vmView?.automaticallyReconfiguresDisplay = true
        matchGuestToWindow()
    }
    @objc func menuRestoreResolution() { restoreGuestResolution() }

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
        // Closing the window stops the VM the way `vmac stop` would (suspend for stopAction: suspend).
        if cfg.performance.stopAction == .suspend {
            Task {
                do { try await suspend() } catch { log("suspend failed (\(error.localizedDescription)); shutting down"); await gracefulStop() }
            }
            return false
        }
        Task { await gracefulStop() }
        return false
    }

    // Takeover: hide Dock and menu bar, send system shortcuts to the guest.
    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposed: NSApplication.PresentationOptions = []) -> NSApplication.PresentationOptions {
        // Takeover: the guest gets ⌘Tab, ⌘H, ⌃↑ and friends (capturesSystemKeys). No .disableProcessSwitching:
        // it also switches off the host's Mission Control and Space swipes, and then the only way out is a
        // shortcut the user may not know. Trackpad system gestures always belong to the host (macOS never hands
        // them to apps), so they stay a way back to the host; ⌃⌥⌘F exits.
        [.fullScreen, .hideDock, .hideMenuBar, .disableHideApplication]
    }
    func windowDidEnterFullScreen(_ notification: Notification) {
        // Takeover: the guest takes the whole screen at its native pixel size.
        vmView?.automaticallyReconfiguresDisplay = true
        applySystemKeyCapture()
        if let s = window?.screen { log("fullscreen on \(s.localizedName)") }
        overlay?.showHint("Press ⌃⌥⌘F to exit fullscreen")
    }
    func windowDidExitFullScreen(_ notification: Notification) {
        overlay?.clearHint()
        vmView?.automaticallyReconfiguresDisplay = cfg.display.autoResize
        if !cfg.display.autoResize { restoreGuestResolution() }
        applySystemKeyCapture()
        if let next = afterFullscreenExit { afterFullscreenExit = nil; DispatchQueue.main.async { next() } }
    }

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
        guestSSH()?.closeShared()   // the guest is gone; don't leave a dead shared SSH connection behind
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
        var inputMode: InputMode?
        var screen: String?
        var withoutData = false
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--mode":
                i += 1
                guard i < args.count, let m = WindowMode(rawValue: args[i]) else { fail(VMacError(.usage, "bad --mode")) }
                mode = m
            case "--input-mode":
                i += 1
                guard i < args.count, let m = InputMode(rawValue: args[i]) else { fail(VMacError(.usage, "bad --input-mode")) }
                inputMode = m
            case "--screen":
                i += 1
                guard i < args.count else { fail(VMacError(.usage, "--screen needs a value")) }
                screen = args[i]
            case "--recovery": recovery = true
            case "--without-data": withoutData = true
            default: path = args[i]
            }
            i += 1
        }
        guard let path else { fail(VMacError(.usage, "usage: vmac __host <path> [--mode headless|window|fullscreen] [--input-mode shared|api|user]")) }

        // A GUI login session is needed for windows; over plain SSH there is none.
        let hasGUI = CGSessionCopyCurrentDictionary() != nil
        if mode != .headless && !hasGUI {
            fail(VMacError(.usage, "no GUI session (e.g. over SSH), so no window can be shown", hint: "use --headless"))
        }

        let host: VMHost
        do { host = try VMHost(bundle: VMBundle(root: URL(fileURLWithPath: path)), mode: mode, recovery: recovery,
                               hasGUI: hasGUI, inputMode: inputMode, screen: screen, withoutData: withoutData) }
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
