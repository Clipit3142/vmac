import AppKit
import Foundation
import Observation
import VMacCore

/// Every VM the window knows about, polled for state every 2 s.
@MainActor @Observable
final class VMLibrary {
    static let shared = VMLibrary()

    var root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    var items: [VMItem] = []
    var selection: String?
    var pendingSelect: String?
    /// key=value edits to put in the selected VM's draft at launch (`__ui --edit`, for checking the window).
    var pendingEdits: [String] = []
    var creations: [CreationJob] = []
    var showNewVM = false
    /// The VM the Clone sheet is open for.
    var cloning: VMItem?
    var tab: SettingsTab = SettingsTab.parse(UserDefaults.standard.string(forKey: "settingsTab") ?? "")?.tab ?? .overview {
        didSet { UserDefaults.standard.set(tab.rawValue, forKey: "settingsTab") }
    }
    /// The Hardware tab's subsection.
    var hardwarePane: HardwarePane = SettingsTab.parse(UserDefaults.standard.string(forKey: "hardwarePane") ?? UserDefaults.standard.string(forKey: "settingsTab") ?? "")?.pane ?? .compute {
        didSet { UserDefaults.standard.set(hardwarePane.rawValue, forKey: "hardwarePane") }
    }
    var host = HostInfo.current()
    var drives: [Drive] = []
    /// What a VM's automatic drive order is: the storage pool, fastest first.
    var poolOrder: [Drive] = []
    var hostLoad = HostLoad.current()

    func refreshDrives() {
        let pool = StoragePool.load()
        drives = DriveScanner.scan(bench: pool.bench).sorted { $0.score > $1.score }
        poolOrder = pool.ranked(for: StorageSpec(), drives: drives)
    }

    private var timer: Timer?
    private var ticks = 0

    var selected: VMItem? { items.first { $0.id == selection } }

    func startPolling() {
        guard timer == nil else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            MainActor.assumeIsolated { VMLibrary.shared.tick() }
        }
    }

    /// Re-scans for VM folders (registry + below the folder `vmac ui` was opened in).
    func refresh() {
        let d = Discovery(cwd: root, environment: [:])
        var paths = d.findBelow(root).map(\.root.path)
        for e in Registry.load().live where !paths.contains(e.path) { paths.append(e.path) }
        var next: [VMItem] = []
        for p in paths {
            if let existing = items.first(where: { $0.id == p }) { next.append(existing) }
            else { next.append(VMItem(bundle: VMBundle(root: URL(fileURLWithPath: p)), library: self)) }
        }
        items = next.sorted { $0.draft.name.localizedCaseInsensitiveCompare($1.draft.name) == .orderedAscending }
        refreshDrives()
        host = HostInfo.current()
        hostLoad = HostLoad.current()
        items.forEach { $0.poll() }
        if let p = pendingSelect { pendingSelect = nil; select(path: p) }
        if selection == nil || selected == nil { selection = items.first?.id }
        if !pendingEdits.isEmpty, let vm = selected {
            var obj = (try? ConfigEditor.object(vm.draft)) ?? [:]
            for e in pendingEdits {
                let kv = e.split(separator: "=", maxSplits: 1).map(String.init)
                if kv.count == 2 { try? ConfigEditor.set(&obj, path: kv[0], raw: kv[1]) }
            }
            if let d = try? JSONSerialization.data(withJSONObject: obj), let c = try? JSONDecoder().decode(VMConfig.self, from: d) { vm.draft = c }
            pendingEdits = []
        }
    }

    func select(path: String) {
        let p = VMBundle(root: URL(fileURLWithPath: path)).root.path
        if !items.contains(where: { $0.id == p }) { refresh() }
        if items.contains(where: { $0.id == p }) { selection = p }
    }

    private func tick() {
        ticks += 1
        items.forEach { $0.poll() }
        for job in creations { job.poll() }
        if creations.contains(where: { $0.finished && !$0.noticed }) {
            creations.filter { $0.finished }.forEach { $0.noticed = true }
            refresh()
        }
        if ticks % 5 == 0 {
            refreshDrives()
            hostLoad = HostLoad.current()
        }
        if ticks % 15 == 0 { refresh() }
    }

    func memoryInUse(excluding item: VMItem) -> ByteSize {
        items.filter { $0.isRunning && $0 !== item }.reduce(ByteSize(bytes: 0)) { $0 + $1.saved.memory }
    }
}

/// The states the window shows (from the host process, or files when it isn't running).
enum VMState: Equatable {
    case stopped, suspended, starting, running, paused, stopping, notInstalled, notSetUp, broken

    var label: String {
        switch self {
        case .stopped: "Stopped"
        case .suspended: "Suspended"
        case .starting: "Starting"
        case .running: "Running"
        case .paused: "Paused"
        case .stopping: "Stopping"
        case .notInstalled: "Not installed"
        case .notSetUp: "Not set up"
        case .broken: "Can't read"
        }
    }

    var symbol: String {
        switch self {
        case .running: "play.circle.fill"
        case .paused: "pause.circle.fill"
        case .suspended: "moon.circle.fill"
        case .starting, .stopping: "circle.dotted.circle"
        case .stopped: "stop.circle"
        case .notInstalled, .notSetUp, .broken: "exclamationmark.circle"
        }
    }
}

/// A command the window ran for a VM, with its live output.
@MainActor @Observable
final class Activity: Identifiable {
    let id = UUID()
    let label: String
    var lines: [String] = []
    var running = true
    var failed = false
    var message = ""
    init(label: String) { self.label = label }
}

@MainActor @Observable
final class VMItem: Identifiable {
    let bundle: VMBundle
    let id: String
    weak var library: VMLibrary?

    /// What's in vmac.json, and the window's edited copy.
    private(set) var saved: VMConfig
    var draft: VMConfig
    var loadError: String?
    private var configMTime: Date?
    var changedOnDisk = false

    var state: VMState = .stopped
    var live: HostStatus?
    var thumbnail: NSImage?
    var activity: Activity?
    var notice: String?
    var snapshots: [String] = []
    private var thumbTask: Task<Void, Never>?
    private var lastThumb = Date.distantPast

    init(bundle: VMBundle, library: VMLibrary) {
        self.bundle = bundle
        self.id = bundle.root.path
        self.library = library
        do {
            let c = try bundle.loadConfig()
            saved = c; draft = c
        } catch {
            let c = VMConfig(name: bundle.root.lastPathComponent)
            saved = c; draft = c
            loadError = (error as? VMacError)?.message ?? error.localizedDescription
        }
        configMTime = Self.mtime(bundle.configURL)
        snapshots = Snapshots(bundle).list()
    }

    var isDirty: Bool { draft != saved }
    var isRunning: Bool { [.running, .paused, .starting, .stopping].contains(state) }
    var isBusy: Bool { activity?.running == true }
    var canStart: Bool { [.stopped, .suspended].contains(state) && !isBusy && !saved.storage.hasNoDrives }
    var canEditDisks: Bool { [.stopped].contains(state) && !isBusy }
    var stopLabel: String { saved.performance.stopAction == .suspend ? "Suspend" : "Stop" }

    var caps: Caps {
        Caps(host: library?.host ?? .current(), memoryInUse: library?.memoryInUse(excluding: self) ?? .init(bytes: 0))
    }

    var check: ConfigRules.Check { ConfigRules.validate(draft, against: saved, caps: caps) }
    var changedKeys: [String] { ConfigRules.changedKeys(saved, draft) }

    /// Badge for a setting: when its change takes effect, given the VM's state.
    func pending(_ key: String) -> ConfigRules.Applies? {
        let a = ConfigRules.applies(key)
        switch a {
        case .create: return .create
        case .nextStart: return isRunning || state == .suspended ? .nextStart : nil
        case .guestSetup: return .guestSetup
        case .now: return nil
        }
    }

    private static func mtime(_ u: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: u.path)[.modificationDate]) as? Date
    }

    // MARK: polling

    func poll() {
        // vmac.json edited elsewhere (CLI, editor): take it if nothing's pending here, else flag it.
        let m = Self.mtime(bundle.configURL)
        if m != configMTime {
            configMTime = m
            if let c = try? bundle.loadConfig(), c != saved {
                if isDirty { changedOnDisk = true } else { saved = c; draft = c }
                loadError = nil
            }
        }
        snapshots = Snapshots(bundle).list()

        guard loadError == nil else { state = .broken; return }
        if bundle.runningPID != nil {
            let b = bundle
            Task {
                let s = await Task.detached { try? ControlClient(bundle: b).get("/v1/status", timeout: 2).check().decode(HostStatus.self) }.value
                self.live = s
                if let s {
                    switch s.state {
                    case "starting": self.state = .starting
                    case "paused": self.state = .paused
                    case "stopping", "suspending": self.state = .stopping
                    default: self.state = .running
                    }
                } else if self.bundle.runningPID != nil {
                    self.state = .starting
                }
            }
            refreshThumbnail()
        } else {
            live = nil
            thumbnail = nil
            if bundle.hasSavedState { state = .suspended }
            else if !bundle.isInstalled { state = .notInstalled }
            else if !bundle.isProvisioned { state = .notSetUp }
            else { state = .stopped }
        }
    }

    func refreshThumbnail(force: Bool = false) {
        guard thumbTask == nil, force || Date().timeIntervalSince(lastThumb) >= 4, state == .running || state == .paused else { return }
        lastThumb = Date()
        let b = bundle
        thumbTask = Task {
            let data = await Task.detached {
                try? ControlClient(bundle: b).get("/v1/screen?preview=1&maxWidth=640&format=jpeg&quality=70", timeout: 5).check().body
            }.value
            if let d = data, let img = NSImage(data: d) { self.thumbnail = img }
            self.thumbTask = nil
        }
    }

    // MARK: settings

    func save() {
        guard isDirty else { return }
        var new = draft
        new.relabelProfile()
        let changed = ConfigRules.changedKeys(saved, new)
        do {
            let warnings = try ConfigRules.save(new, old: saved, bundle: bundle)
            configMTime = Self.mtime(bundle.configURL)
            saved = new; draft = new
            changedOnDisk = false
            var notes = warnings + ConfigRules.notes(changed: changed.filter { !(isRunning && ($0.hasPrefix("shares") || ConfigRules.isLiveNetwork($0))) }, running: isRunning, suspended: state == .suspended)
            if isRunning && changed.contains(where: ConfigRules.isLiveNetwork) {
                let path = bundle.root.path
                Task {
                    let r = await CLI.run(["net", "apply", "--vm", path])
                    self.notice = (self.notice ?? "Saved.") + (r.ok ? " Network rules updated in the running VM." : " " + r.message.replacingOccurrences(of: "error: ", with: "").capitalizedFirst + ".")
                }
            }
            if isRunning && changed.contains(where: { $0.hasPrefix("shares") }) {
                // Shared folders can change on the running VM; `vmac share apply` says if it can't.
                let path = bundle.root.path
                Task {
                    let r = await CLI.run(["share", "apply", "--vm", path])
                    self.notice = (self.notice ?? "Saved.") + (r.ok ? " Shared folders updated in the running VM." : " " + r.message.replacingOccurrences(of: "error: ", with: "").capitalizedFirst + ".")
                }
                notes.removeAll { $0.hasPrefix("shares") }
            }
            notice = notes.isEmpty ? "Saved." : "Saved. " + notes.map { $0.capitalizedFirst }.joined(separator: ". ") + "."
        } catch {
            notice = (error as? VMacError)?.message ?? error.localizedDescription
        }
    }

    func revert() {
        if let c = try? bundle.loadConfig() { saved = c }
        draft = saved
        changedOnDisk = false
        configMTime = Self.mtime(bundle.configURL)
    }

    func apply(profile: PerfProfile) -> [String] { draft.apply(profile: profile) }

    // MARK: commands (run through the CLI)

    /// Runs `vmac <args> --vm <this>` and shows its progress and outcome.
    func run(_ label: String, _ args: [String], success: String? = nil, then: (() -> Void)? = nil) {
        guard !isBusy else { return }
        let a = Activity(label: label)
        activity = a
        notice = nil
        Task {
            let r = await CLI.run(args + ["--vm", bundle.root.path]) { a.lines.append($0) }
            a.running = false
            a.failed = !r.ok
            a.message = r.ok ? (success ?? "") : r.message
            self.poll()
            self.library?.items.forEach { $0.poll() }
            if r.ok { then?() }
            if r.ok && a.lines.count <= 3 {
                try? await Task.sleep(for: .seconds(4))
                if self.activity === a { self.activity = nil }
            }
        }
    }

    func start(window: Bool) {
        run(state == .suspended ? "Resuming…" : "Starting…", ["start"] + (window ? ["--window"] : []))
    }
    func stop(shutdown: Bool = false) {
        let suspend = !shutdown && saved.performance.stopAction == .suspend
        run(suspend ? "Suspending…" : "Shutting down…", ["stop"] + (shutdown ? ["--shutdown"] : []))
    }
    func forceStop() { run("Force stopping…", ["stop", "--force"]) }
    func showWindow() { run("Opening window…", ["view"]) }
    func pauseOrResume() { state == .paused ? run("Resuming…", ["resume"]) : run("Pausing…", ["pause"]) }
    func applyGuestSettings() { run("Applying region and guest settings…", ["config", "apply"], success: "Applied to the guest.") }
    func takeSnapshot(_ name: String) { run("Taking snapshot \(name)…", ["snapshot", "create", name], success: "Snapshot \(name) taken.") }
    func restoreSnapshot(_ name: String) { run("Restoring \(name)…", ["snapshot", "restore", name, "--yes"], success: "Restored \(name).") { self.revert() } }
    func deleteSnapshot(_ name: String) { run("Deleting snapshot \(name)…", ["snapshot", "delete", name], success: "Deleted \(name).") }
    func moveDisks(to drive: String) { run("Moving disks to \(drive)…", ["disk", "move", drive], success: "Moved to \(drive).") { self.revert() } }
    func addDisk(size: ByteSize, drive: String?, label: String?) {
        var args = ["disk", "add", size.description]
        if let d = drive { args += ["--drive", d] }
        if let l = label, !l.isEmpty { args += ["--label", l] }
        run("Adding a \(size) data disk…", args, success: "Data disk added; the guest formats it at the next start.") { self.revert() }
    }
    func growDisk(_ name: String, to size: ByteSize) {
        run("Growing \(name) to \(size)…", ["disk", "grow", name, size.description], success: "\(name) is now \(size); the guest uses the new space after the next start.") { self.revert() }
    }
    func removeDisk(_ name: String) { run("Removing \(name)…", ["disk", "remove", name, "--yes"], success: "Removed \(name).") { self.revert() } }
    var pendingGuestSteps: [String] { GuestTasks.load(bundle).names }

    func clone(name: String, parent: String, snapshot: String?) {
        var args = ["clone", bundle.root.path, name, "--in", parent]
        if let s = snapshot { args += ["--snapshot", s] }
        let path = URL(fileURLWithPath: parent).appendingPathComponent(name).path
        run("Cloning to \(name)…", args, success: "Cloned to \(name).") { [weak library] in
            library?.refresh()
            library?.select(path: path)
        }
    }

    func bench() { run("Running benchmark (about 4 minutes)…", ["perf", "bench"], success: "Benchmark done.") }
    func discardState() {
        bundle.discardState()
        notice = "Saved session discarded; the next start boots fresh."
        poll()
    }

    var password: String? { (try? Credentials.load(bundle))?.password }
}

/// A `vmac create` running detached; its output goes to a log file the window tails.
@MainActor @Observable
final class CreationJob: Identifiable {
    let id = UUID()
    let name: String
    let path: String
    let log: URL
    let pid: pid_t
    var lastLine = "starting…"
    var progress: Double?
    var finished = false
    var failed = false
    var noticed = false

    init(name: String, path: String, log: URL, pid: pid_t) {
        self.name = name; self.path = path; self.log = log; self.pid = pid
    }

    func poll() {
        guard !finished else { return }
        if let text = try? String(contentsOf: log, encoding: .utf8) {
            let lines = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).map(String.init).filter { !$0.isEmpty }
            if let l = lines.last { lastLine = l }
            if let p = lines.last(where: { $0.hasPrefix("install ") && $0.hasSuffix("%") }),
               let n = Double(p.dropFirst(8).dropLast().split(separator: " ").last ?? "") {
                progress = n / 100
            }
        }
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) == pid || (kill(pid, 0) != 0 && errno == ESRCH) {
            finished = true
            failed = !(status & 0x7f == 0 && (status >> 8) & 0xff == 0)
        }
    }
}


extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
