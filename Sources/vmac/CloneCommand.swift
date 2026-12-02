import ArgumentParser
import Foundation
import VMacCore

struct Clone: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Make a new VM from an existing one (or one of its snapshots) in seconds instead of a fresh install.",
        discussion: """
        Disks on the same drive become APFS clones: instant, and they share space until either VM writes. The clone
        gets its own machine ID, MAC address, API token and host name (set at its first start), the same account and
        password, and a `clean` snapshot of its own. Clone a snapshot to copy a running or suspended VM.
          vmac clone dev bot
          vmac clone dev bot --snapshot clean --in ~/agents
          vmac clone dev big --drive internal        # copy the disks to another drive
        """)

    @Argument(help: "The VM to copy: a name from `vmac list` or a path.") var source: String
    @Argument(help: "Name of the new VM; also its folder name.") var name: String
    @Option(name: .long, help: "Parent folder for the new VM (default: current folder).") var `in`: String?
    @Option(name: .long, help: "Copy this snapshot of the source instead of its current disks.") var snapshot: String?
    @Option(name: .long, help: "Put the disks on this drive (copies instead of cloning).") var drive: String?
    @Option(name: .long, help: "Lift a cap: disk.") var override: [String] = []
    @Flag(name: .long, help: "Show what would happen without doing it.") var dryRun = false
    @OptionGroup var globals: JSONOption

    @MainActor
    func run() async throws {
        try await handle(json: globals.json) {
            let src = try Discovery().resolve(source)
            var r = Cloner.Request(source: src, name: name, parent: URL(fileURLWithPath: Paths.expandTilde(`in` ?? FileManager.default.currentDirectoryPath)))
            r.snapshot = snapshot
            r.drive = drive
            r.dryRun = dryRun
            for o in override { try r.overrides.enable(o) }
            let t0 = Date()
            let srcName = (try? src.loadConfig().name) ?? source
            if !globals.json { Output.err("cloning \(srcName)\(snapshot.map { " (snapshot \($0))" } ?? "") to \(name)…") }
            let dry = DryRunLog(json: globals.json && dryRun)
            let b = try Cloner(log: { if dryRun { dry.add($0) } else if !globals.json { Output.err($0) } }).clone(r)
            guard !dryRun else { return dry.finish() }
            if globals.json { Output.json(["path": b.root.path, "name": name, "source": srcName]); return }
            print("""
            cloned \(srcName) to \(name) in \(Int(Date().timeIntervalSince(t0).rounded())) s: \(b.root.path)
              same account and password as \(srcName); host name becomes \(name) at its first start
              start it:  vmac start --vm \(b.root.path)
            """)
        }
    }
}

/// `vmac create <name> --from <vm>[:<snapshot>]`: a clone with some create options applied on top.
enum CreateFrom {
    @MainActor
    static func run(_ c: Create, from: String, log: @escaping @MainActor (String) -> Void = { Output.err($0) }) throws -> VMBundle {
        var unsupported: [String] = []
        if c.macos != "latest" { unsupported.append("--macos") }
        if c.password != nil { unsupported.append("--password") }
        if c.fullName != nil { unsupported.append("--full-name") }
        if c.sudoNopasswd { unsupported.append("--sudo-nopasswd") }
        if !c.dataDisks.isEmpty { unsupported.append("--data (add disks later with `vmac disk add`)") }
        if c.keepIpsw { unsupported.append("--keep-ipsw") }
        if c.driveOrder != nil { unsupported.append("--drive-order (sort the new VM's drives with `vmac disk drives sort`)") }
        if c.noWarmSnapshot { unsupported.append("--no-warm-snapshot") }
        if c.noAutomationDefaults { unsupported.append("--no-automation-defaults") }
        let driveList = c.drives?.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) } ?? []
        if driveList.count > 1 { unsupported.append("--drives with more than one drive") }
        guard unsupported.isEmpty else {
            throw VMacError(.usage, "--from copies an installed VM, so these don't apply: \(unsupported.joined(separator: ", "))",
                            hint: "the account, password and installer come from the source VM")
        }

        // "dev" or "dev:clean" (a path may contain ':' only if it exists as is).
        var sel = from, snap: String?
        if !FileManager.default.fileExists(atPath: Paths.expandTilde(from)), let i = from.lastIndex(of: ":") {
            sel = String(from[..<i]); snap = String(from[from.index(after: i)...])
        }
        let src = try Discovery().resolve(sel)
        var r = Cloner.Request(source: src, name: c.name, parent: URL(fileURLWithPath: Paths.expandTilde(c.in ?? FileManager.default.currentDirectoryPath)))
        r.snapshot = snap
        r.drive = driveList.first
        r.dryRun = c.dryRun
        for o in c.override { try r.overrides.enable(o) }

        let srcCfg = try src.loadConfig()
        if let d = c.disk, d < srcCfg.storage.boot.size {
            throw VMacError(.usage, "\(srcCfg.name)'s boot disk is \(srcCfg.storage.boot.size); a clone can't be smaller")
        }
        let cloner = Cloner(log: log)
        // Check the changed settings against the caps before copying anything.
        var preview = try cloner.plan(r).config
        try apply(c, to: &preview)
        let check = ConfigRules.validate(preview, against: preview, caps: Caps(host: .current(), memoryInUse: RunningVMs.memoryInUse()))
        if let e = check.errors.first { throw e.asError }
        check.warnings.forEach { log("warning: \($0)") }
        if c.dryRun {
            log("dry run: would clone \(srcCfg.name)\(snap.map { " (snapshot \($0))" } ?? "") to \(r.parent.appendingPathComponent(c.name).path) with \(preview.cpu) CPU, \(preview.memory) RAM, \(preview.display.width)x\(preview.display.height)@\(preview.display.ppi)")
            _ = try cloner.clone(r)
            return VMBundle(root: r.parent.appendingPathComponent(c.name))
        }

        let b = try cloner.clone(r)
        var cfg = try b.loadConfig()
        try apply(c, to: &cfg)
        try cfg.save(to: b.root)
        if let d = c.disk, d > cfg.storage.boot.size {
            let url = try b.resolve(cfg.storage.boot, drives: DriveScanner.scan())
            Output.err("growing the boot disk to \(d)…")
            _ = try DiskGrow.grow(url, to: d)
            cfg.storage.boot.size = ByteSize(bytes: (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? d.bytes)
            try cfg.save(to: b.root)
            try GuestTasks.add(GuestTasks(grow: true), to: b)
            // The clone's own `clean` snapshot should match its disk.
            try Snapshots(b).delete("clean", cfg: cfg, drives: DriveScanner.scan())
            try Snapshots(b).create("clean", cfg: cfg, drives: DriveScanner.scan())
        }
        return b
    }

    /// The create options that make sense on a copy: hardware, display, profile, network, shares, region.
    static func apply(_ c: Create, to cfg: inout VMConfig) throws {
        if let v = c.cpu { cfg.cpu = v }
        if let v = c.memory { cfg.memory = v }
        if let d = c.display {
            if d.isNative {
                if let s = HostInfo.current().largestScreen { cfg.display.width = s.width; cfg.display.height = s.height }
            } else {
                cfg.display.width = d.width; cfg.display.height = d.height
                if let p = d.ppi { cfg.display.ppi = p }
            }
        }
        if let p = c.profile { _ = cfg.apply(profile: p) }
        if let n = c.network { cfg.network.mode = n }
        try Create.applyNet(c, to: &cfg.network)
        if !c.share.isEmpty { cfg.shares = try c.share.map(Create.parseShare) }
        if c.noAudio { cfg.audio.output = false }
        if let v = c.locale { cfg.region.locale = v }
        if let v = c.language { cfg.region.languages = v.split(separator: ",").map(String.init) }
        if let v = c.timezone { cfg.region.timezone = v }
        if let v = c.keyboardLayout { cfg.region.keyboardLayouts = v.split(separator: ",").map(String.init) }
        if let v = c.units { cfg.region.units = v }
        if let v = c.hostname { cfg.region.hostname = v }
        if let v = c.appearance { cfg.guest.appearance = v }
        for o in c.override { try cfg.overrides.enable(o) }
        cfg.relabelProfile()
    }
}

/// What a `--dry-run` would do: printed as it happens, or under --json collected into one
/// `{message, warnings, notes}` object.
@MainActor
final class DryRunLog {
    let json: Bool
    private var lines: [String] = []
    init(json: Bool) { self.json = json }

    func add(_ line: String) { json ? lines.append(line) : Output.err(line) }

    func finish() {
        guard json else { return }
        func strip(_ p: String, _ s: String) -> String? { s.hasPrefix(p) ? String(s.dropFirst(p.count)) : nil }
        let message = lines.last { $0.hasPrefix("dry run: ") }.map { String($0.dropFirst(9)) } ?? "dry run: nothing to do"
        let warnings = lines.compactMap { strip("warning: ", $0) }
        let notes = lines.filter { !$0.hasPrefix("dry run: ") && !$0.hasPrefix("warning: ") }.map { (strip("note: ", $0) ?? $0).trimmingCharacters(in: .whitespaces) }
        Output.done(true, message, warnings: warnings, notes: notes, details: ["dryRun": "true"])
    }
}
