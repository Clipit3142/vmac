import AppKit
import ArgumentParser
import Foundation
import SwiftUI
import VMacCore

/// `vmac ui`: the settings window (PLAN.md §12a). It runs as its own detached process (`vmac __ui`), so the
/// terminal returns at once and the window outlives it. A second `vmac ui` brings the open window forward.
struct UICmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ui", abstract: "Open the VMac settings window.",
        discussion: """
        Lists your VMs (registered ones and those below the current folder) with their state and a live
        thumbnail, and edits every vmac.json setting with the same checks as `vmac config set`.
        Start, stop and create run the same commands you'd type.
        """)

    @Flag(name: .long, help: "Run in this terminal instead of detaching (for debugging).") var foreground = false
    @OptionGroup var globals: Globals

    func run() throws {
        try runSync(json: globals.json) {
            guard CGSessionCopyCurrentDictionary() != nil else {
                throw VMacError(.usage, "no GUI session (e.g. over SSH), so the window can't be shown")
            }
            let cwd = FileManager.default.currentDirectoryPath
            let select = try? globals.vm.map { try Discovery().resolve($0).root.path } ?? nil
            if let pid = UIInstance.runningPID() {
                UIInstance.requestSelect(select)
                kill(pid, SIGUSR1)
                print("settings window is already open (pid \(pid)); brought it forward")
                return
            }
            guard let raw = Bundle.main.executablePath else { throw VMacError(.io, "can't locate the vmac executable") }
            var args = [URL(fileURLWithPath: raw).resolvingSymlinksInPath().path, "__ui", "--root", cwd]
            if let s = select { args += ["--select", s] }
            if foreground {
                let cargs = args.map { strdup($0) } + [nil]
                execv(args[0], cargs)
                throw VMacError(.io, "couldn't start the window: \(String(cString: strerror(errno)))")
            }
            try Paths.ensureVmacHome()
            let pid = try Spawner.detached(args, log: UIInstance.logURL.path)
            print("opened the settings window (pid \(pid))")
        }
    }
}

/// One settings window per user: ~/.vmac/ui.pid, SIGUSR1 to bring it forward (and select a VM).
enum UIInstance {
    static var pidURL: URL { Paths.vmacHome.appendingPathComponent("ui.pid") }
    static var selectURL: URL { Paths.vmacHome.appendingPathComponent("ui.select") }
    static var logURL: URL { Paths.vmacHome.appendingPathComponent("ui.log") }

    static func runningPID() -> pid_t? {
        guard let s = try? String(contentsOf: pidURL, encoding: .utf8),
              let pid = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0, pid != getpid(),
              kill(pid, 0) == 0 else { return nil }
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        let exe = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return exe.hasSuffix("/vmac") ? pid : nil
    }

    static func requestSelect(_ path: String?) {
        if let p = path { try? p.write(to: selectURL, atomically: true, encoding: .utf8) }
    }

    static func cleanUp() {
        if (try? String(contentsOf: pidURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) == "\(getpid())" {
            try? FileManager.default.removeItem(at: pidURL)
        }
    }

    static func takeSelect() -> String? {
        defer { try? FileManager.default.removeItem(at: selectURL) }
        return (try? String(contentsOf: selectURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum UIEntry {
    static func main(_ args: [String]) -> Never {
        var root = FileManager.default.currentDirectoryPath
        var select: String?
        var tab: (tab: SettingsTab, pane: HardwarePane?)?
        var newVM = false
        var edits: [String] = []
        var snapshotDir: String?
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--root" where i + 1 < args.count: i += 1; root = args[i]
            case "--select" where i + 1 < args.count: i += 1; select = args[i]
            // For checking the window without clicking: open on a tab, or with the New VM sheet.
            case "--tab" where i + 1 < args.count: i += 1; tab = SettingsTab.parse(args[i])
            case "--new-vm": newVM = true
            case "--snapshot" where i + 1 < args.count: i += 1; snapshotDir = args[i]
            case "--edit" where i + 1 < args.count: i += 1; edits.append(args[i])
            default: break
            }
            i += 1
        }
        try? Paths.ensureVmacHome()
        try? "\(getpid())".write(to: UIInstance.pidURL, atomically: true, encoding: .utf8)
        MainActor.assumeIsolated {
            let lib = VMLibrary.shared
            lib.root = URL(fileURLWithPath: root)
            lib.pendingSelect = select
            if let t = tab { lib.tab = t.tab; if let p = t.pane { lib.hardwarePane = p } }
            lib.showNewVM = newVM
            lib.pendingEdits = edits
            UIAppDelegate.snapshotDir = snapshotDir
        }
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = UIAppDelegate()
            app.delegate = delegate
            app.run()
            _ = delegate
        }
        exit(0)
    }
}

/// The app: an AppKit shell (menus, windows) around SwiftUI views. SwiftUI's own App lifecycle doesn't open
/// windows at launch in this bundle (it's LSUIElement so VM hosts stay out of the Dock), so the windows are
/// made here.
@MainActor
final class UIAppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    var signalSource: DispatchSourceSignal?
    var mainWindow: NSWindow?
    var settingsWindow: NSWindow?
    let library = VMLibrary.shared

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.mainMenu = makeMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        showMain()
        bringForward()
        signal(SIGUSR1, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        s.setEventHandler {
            MainActor.assumeIsolated {
                if let p = UIInstance.takeSelect() { VMLibrary.shared.select(path: p) }
                (NSApp.delegate as? UIAppDelegate)?.showMain()
                (NSApp.delegate as? UIAppDelegate)?.bringForward()
            }
        }
        s.resume()
        signalSource = s
        if let dir = Self.snapshotDir {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { MainActor.assumeIsolated { self.snapshotAndQuit(dir) } }
        }
        // SIGTERM (e.g. `kill`): quit normally so the pid file goes away.
        signal(SIGTERM, SIG_IGN)
        let t = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        t.setEventHandler { MainActor.assumeIsolated { UIInstance.cleanUp(); exit(0) } }
        t.resume()
        termSource = t
    }
    var termSource: DispatchSourceSignal?

    /// `__ui --snapshot <dir>`: render every window to <dir>/window-N.png after a few seconds, then quit.
    /// Works without a lit screen (for checking the window from a script).
    static var snapshotDir: String?

    func snapshotAndQuit(_ dir: String) {
        for (n, w) in NSApp.windows.filter({ $0.isVisible && $0.frame.width > 520 }).enumerated() {
            guard let v = w.contentView?.superview ?? w.contentView,
                  let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("window-\(n).png"))
        }
        UIInstance.cleanUp()
        exit(0)
    }

    func showMain() {
        if mainWindow == nil {
            let host = NSHostingController(rootView: LibraryView().environment(library).frame(minWidth: 860, minHeight: 560))
            host.sceneBridgingOptions = [.toolbars, .title]
            let w = NSWindow(contentViewController: host)
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.setContentSize(NSSize(width: 1080, height: 720))
            w.setFrameAutosaveName("VMacMain")
            w.isReleasedWhenClosed = false
            w.toolbarStyle = .unified
            if !w.setFrameUsingName("VMacMain") { w.center() }
            mainWindow = w
        }
        if mainWindow?.isMiniaturized == true { mainWindow?.deminiaturize(nil) }
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    /// Makes the window frontmost and switches to its Space. `vmac ui` starts this process in the background,
    /// and since macOS 14 a background app's `NSApp.activate()` is ignored unless the front app yields, so the
    /// window would open behind the terminal. The older call still activates; activating switches Spaces.
    func bringForward() {
        NSApp.unhide(nil)
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        Self.forceActivate()
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    @available(macOS, deprecated: 14)
    private static func forceActivate() { NSApp.activate(ignoringOtherApps: true) }

    @objc func showSettings(_ sender: Any?) {
        if settingsWindow == nil {
            let host = NSHostingController(rootView: StoragePoolSettings().frame(width: 620, height: 420))
            let w = NSWindow(contentViewController: host)
            w.styleMask = [.titled, .closable]
            w.title = "Storage Pool"
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMain() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let dirty = library.items.filter(\.isDirty).map(\.draft.name)
        guard !dirty.isEmpty else { return .terminateNow }
        let a = NSAlert()
        a.messageText = "Unsaved changes to \(dirty.joined(separator: ", "))"
        a.informativeText = "Quit anyway and lose them?"
        a.addButton(withTitle: "Cancel")
        a.addButton(withTitle: "Quit")
        return a.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) { UIInstance.cleanUp() }

    // MARK: menus

    func makeMenu() -> NSMenu {
        let main = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            top.submenu = m
            main.addItem(top)
            return m
        }
        func item(_ t: String, _ a: Selector?, _ k: String = "", _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k)
            i.keyEquivalentModifierMask = mods
            if let target { i.target = target } else if let a, responds(to: a) { i.target = self }
            return i
        }
        let sep = { NSMenuItem.separator() }
        _ = menu("VMac", [
            item("About VMac", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApp), sep(),
            item("Settings…", #selector(showSettings(_:)), ","), sep(),
            item("Hide VMac", #selector(NSApplication.hide(_:)), "h", target: NSApp),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option], target: NSApp),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:)), target: NSApp), sep(),
            item("Quit VMac", #selector(NSApplication.terminate(_:)), "q", target: NSApp),
        ])
        _ = menu("File", [
            item("New VM…", #selector(newVM(_:)), "n"), sep(),
            item("Save Settings", #selector(saveSettings(_:)), "s"),
            item("Revert Settings", #selector(revertSettings(_:))), sep(),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        _ = menu("Edit", [
            item("Undo", Selector(("undo:")), "z"), item("Redo", Selector(("redo:")), "z", [.command, .shift]), sep(),
            item("Cut", #selector(NSText.cut(_:)), "x"), item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"), item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        _ = menu("VM", [
            item("Start", #selector(vmStart(_:)), "r"),
            item("Start in Window", #selector(vmStartWindow(_:)), "r", [.command, .shift]),
            item("Show Window", #selector(vmShowWindow(_:)), "o"), sep(),
            item("Stop", #selector(vmStop(_:)), "."),
            item("Shut Down", #selector(vmShutdown(_:))),
            item("Force Stop", #selector(vmForceStop(_:))), sep(),
            item("Apply Region and Guest Settings", #selector(vmApply(_:))),
            item("Clone…", #selector(vmClone(_:)), "d"),
            item("Reveal in Finder", #selector(vmReveal(_:))),
            item("Refresh", #selector(refresh(_:)), "r", [.command, .option]),
        ])
        let window = menu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))), sep(),
            item("VMac", #selector(showMainWindow(_:)), "0"),
        ])
        NSApp.windowsMenu = window
        return main
    }

    var vm: VMItem? { library.selected }

    @objc func newVM(_ s: Any?) { showMain(); library.showNewVM = true }
    @objc func saveSettings(_ s: Any?) { vm?.save() }
    @objc func revertSettings(_ s: Any?) { vm?.revert() }
    @objc func vmStart(_ s: Any?) { vm?.start(window: false) }
    @objc func vmStartWindow(_ s: Any?) { vm?.start(window: true) }
    @objc func vmShowWindow(_ s: Any?) { vm?.showWindow() }
    @objc func vmStop(_ s: Any?) { vm?.stop() }
    @objc func vmShutdown(_ s: Any?) { vm?.stop(shutdown: true) }
    @objc func vmForceStop(_ s: Any?) { vm?.forceStop() }
    @objc func vmApply(_ s: Any?) { vm?.applyGuestSettings() }
    @objc func vmClone(_ s: Any?) { if let v = vm { showMain(); library.cloning = v } }
    @objc func vmReveal(_ s: Any?) { vm.map { NSWorkspace.shared.activateFileViewerSelecting([$0.bundle.configURL]) } }
    @objc func refresh(_ s: Any?) { library.refresh() }
    @objc func showMainWindow(_ s: Any?) { showMain() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let v = vm
        switch item.action {
        case #selector(saveSettings(_:)): return v?.isDirty == true && v?.check.ok == true
        case #selector(revertSettings(_:)): return v?.isDirty == true
        case #selector(vmStart(_:)), #selector(vmStartWindow(_:)): return v?.canStart == true
        case #selector(vmStop(_:)):
            item.title = v?.stopLabel ?? "Stop"
            return v?.isRunning == true && v?.isBusy == false
        case #selector(vmShowWindow(_:)), #selector(vmShutdown(_:)): return v?.isRunning == true && v?.isBusy == false
        case #selector(vmForceStop(_:)): return v?.isRunning == true
        case #selector(vmApply(_:)): return v?.state == .running && v?.isDirty == false && v?.isBusy == false
        case #selector(vmReveal(_:)): return v != nil
        case #selector(vmClone(_:)): return v != nil && v?.isBusy == false
        default: return true
        }
    }
}
