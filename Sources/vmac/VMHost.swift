import AppKit
import Foundation
import Virtualization
import VMacCore

/// The long-lived process that owns a running VM (PLAN.md §2). Started by `vmac start`, or in the
/// foreground with `vmac start --foreground`. Control socket and live window toggling come in P3/P4;
/// for now it is controlled with signals: SIGTERM/SIGINT graceful stop, SIGUSR1 force stop.
@MainActor
final class VMHost: NSObject, NSWindowDelegate {
    let bundle: VMBundle
    let cfg: VMConfig
    let mode: WindowMode
    let recovery: Bool
    var runner: VMRunner!
    var window: NSWindow?
    var vmView: VZVirtualMachineView?
    var signalSources: [DispatchSourceSignal] = []
    var stopping = false
    var escapeMonitor: Any?

    init(bundle: VMBundle, mode: WindowMode, recovery: Bool) throws {
        self.bundle = bundle
        self.cfg = try bundle.loadConfig()
        self.mode = mode
        self.recovery = recovery
    }

    /// Starts the VM (and the window, if any). Must be called from a task on a main thread whose run loop is
    /// already running (see HostEntry); it never blocks the main thread itself.
    func start() async throws {
        guard bundle.isInstalled else { throw VMacError(.wrongState, "\(cfg.name) was never installed; recreate it with `vmac create`") }
        if let pid = bundle.runningPID, pid != getpid() { throw VMacError(.wrongState, "\(cfg.name) is already running (pid \(pid))") }
        if RunningVMs.count() >= Caps.maxRunningVMs {
            throw VMacError(.capExceeded, "macOS allows at most \(Caps.maxRunningVMs) macOS VMs running at once", hint: "stop one with `vmac stop --vm <name>`")
        }
        if mode != .headless && cfg.graphics == .none {
            throw VMacError(.usage, "this VM has graphics: none, so it can't show a window")
        }

        let drives = DriveScanner.scan()
        let configuration = try MachineBuilder.build(bundle, config: cfg, drives: drives)
        runner = VMRunner(bundle: bundle, configuration: configuration)

        try "\(getpid())\n".write(to: bundle.pidURL, atomically: true, encoding: .utf8)
        setState("starting")
        installSignalHandlers()

        do { try await runner.start(recovery: recovery) } catch {
            setState("error: \(error)")
            cleanup()
            throw error
        }
        setState("running")
        log("\(cfg.name) running (\(mode.rawValue), \(cfg.cpu) CPU, \(cfg.memory) RAM)")

        Task { @MainActor in
            await runner.waitUntilStopped()
            let err = runner.stopError
            log(err.map { "VM stopped with error: \($0.localizedDescription)" } ?? "VM stopped")
            setState(err.map { "error: \($0.localizedDescription)" } ?? "stopped")
            cleanup()
            exit(err == nil ? 0 : 1)
        }

        if mode != .headless { showWindow() }
    }

    // MARK: window

    func showWindow() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.mainMenu = makeMenu()

        let view = VZVirtualMachineView()
        view.virtualMachine = runner.vm
        view.capturesSystemKeys = cfg.window.captureSystemKeys || mode == .fullscreen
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
        w.collectionBehavior = [.fullScreenPrimary]
        if !cfg.display.autoResize { w.contentAspectRatio = size }
        w.center()
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(view)
        window = w
        app.activate()

        // ⌃⌥⌘F leaves (or enters) fullscreen; caught before the guest sees it.
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if mods == [.control, .option, .command], e.charactersIgnoringModifiers?.lowercased() == "f" {
                MainActor.assumeIsolated { self?.window?.toggleFullScreen(nil) }
                return nil
            }
            return e
        }
        if mode == .fullscreen { DispatchQueue.main.async { w.toggleFullScreen(nil) } }
    }

    func makeMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Stop \(cfg.name)", action: #selector(menuStop), keyEquivalent: "q").target = self
        appMenu.addItem(withTitle: "Force Stop", action: #selector(menuForceStop), keyEquivalent: "").target = self
        appItem.submenu = appMenu

        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let viewMenu = NSMenu(title: "View")
        let fs = viewMenu.addItem(withTitle: "Toggle Fullscreen (⌃⌥⌘F)", action: #selector(menuFullscreen), keyEquivalent: "")
        fs.target = self
        viewMenu.addItem(withTitle: "Capture System Keys", action: #selector(menuCaptureKeys), keyEquivalent: "").target = self
        viewItem.submenu = viewMenu
        return main
    }

    @objc func menuStop() { Task { await gracefulStop() } }
    @objc func menuForceStop() { Task { await runner.forceStop() } }
    @objc func menuFullscreen() { window?.toggleFullScreen(nil) }
    @objc func menuCaptureKeys(_ sender: NSMenuItem) {
        guard let v = vmView else { return }
        v.capturesSystemKeys.toggle()
        sender.state = v.capturesSystemKeys ? .on : .off
    }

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

    // MARK: stopping

    func gracefulStop() async {
        guard !stopping else { return }
        stopping = true
        setState("stopping")
        log("stopping \(cfg.name)…")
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

    func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGUSR1] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if sig == SIGUSR1 || (sig == SIGINT && self.stopping) {
                        Task { await self.runner.forceStop() }
                    } else {
                        Task { await self.gracefulStop() }
                    }
                }
            }
            src.resume()
            signalSources.append(src)
        }
    }

    // MARK: bookkeeping

    var stateURL: URL { bundle.dotDir.appendingPathComponent("host.state") }

    func setState(_ s: String) { try? (s + "\n").write(to: stateURL, atomically: true, encoding: .utf8) }

    func cleanup() {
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
        do { host = try VMHost(bundle: VMBundle(root: URL(fileURLWithPath: path)), mode: mode, recovery: recovery) }
        catch { fail(error) }

        if hasGUI {
            NSApplication.shared.setActivationPolicy(mode == .headless ? .prohibited : .regular)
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
