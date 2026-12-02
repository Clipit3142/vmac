import ArgumentParser
import Foundation
import VMacCore

struct Create: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Create a new VM folder and install a clean macOS with a single 'admin' user.",
        discussion: """
        Makes <parent>/<name>/ holding the config, a random password (credentials.json) and keys.
        Disk images go on the fastest drive in the storage pool (see `vmac storage list`).
        Examples:
          vmac create dev
          vmac create big --memory 6G --disk 120G --display 2560x1600@144
          vmac create tiny --disk 50G --drives ed256gb --locale it_IT --timezone Europe/Rome
          vmac create bot --profile agent      # headless agent VM: small display, stop = suspend
        """
    )

    @Argument(help: "VM name; also the folder name.") var name: String
    @Option(name: .long, help: "Parent folder (default: current folder).") var `in`: String?

    @Option(help: "CPU cores (capped; default: half the host, at least 2).") var cpu: Int?
    @Option(help: "Memory, e.g. 4G (capped at host RAM − 2G).") var memory: ByteSize?
    @Option(help: "Total disk size, e.g. 64G (default). Overflow beyond the fastest drive becomes data volumes.") var disk: ByteSize?
    @Option(name: .customLong("data"), help: "Extra data disk SIZE[@DRIVE], repeatable.") var dataDisks: [String] = []
    @Option(help: "Drives for the disks, highest priority first (names, UUIDs or 'internal', comma-separated; any mounted APFS drive). The boot disk goes on the first with room, overflow on the next. Saved as the VM's drive list (`vmac disk drives`).") var drives: String?
    @Option(name: .long, help: "Sort the drives (from --drives, or the storage pool) first: speed, free, capacity or name.") var driveOrder: String?
    @Option(help: "Display WIDTHxHEIGHT[@PPI] or 'native'.") var display: Resolution?
    @Option(help: "macOS installer: 'latest', a cached build, or a path to an .ipsw.") var macos = "latest"

    @Option(help: "Password for 'admin' (default: random, saved in credentials.json).") var password: String?
    @Option(help: "Full name for the account.") var fullName: String?
    @Flag(help: "Let 'admin' use sudo without a password (opt-in).") var sudoNopasswd = false

    @Option(help: "Locale, e.g. en_US, it_IT.") var locale: String?
    @Option(help: "Preferred languages, comma-separated, e.g. en-US,it.") var language: String?
    @Option(help: "Time zone, e.g. Europe/Rome, or 'auto' (same as this Mac).") var timezone: String?
    @Option(help: "Keyboard layouts, comma-separated (default: U.S.).") var keyboardLayout: String?
    @Option(help: "Units: metric or imperial.") var units: String?
    @Option(help: "Guest host name (default: VM name).") var hostname: String?
    @Option(help: "light or dark.") var appearance: String?
    @Flag(help: "Skip automation-friendly guest defaults (autocorrect off, no sleep, …).") var noAutomationDefaults = false

    @Option(help: "vmac (default: vmac's router, internet but not this Mac or the LAN), nat (Apple's NAT) or none.") var network: NetworkMode?
    @Option(help: "Network rule (mode vmac): let the guest reach an address, CIDR, name, host or lan. Repeatable.") var allow: [String] = []
    @Option(help: "Network rule (mode vmac): block an address, CIDR, name or internet. Repeatable.") var block: [String] = []
    @Option(help: "Port forward (mode vmac): [BIND:]HOSTPORT:GUESTPORT, e.g. 8080:80. Repeatable.") var forward: [String] = []
    @Option(help: "Share a host folder: PATH[:rw] (read-only unless :rw), repeatable.") var share: [String] = []
    @Flag(help: "No audio device.") var noAudio = false
    @Option(help: "Performance profile: agent, balanced (default) or desktop (see `vmac perf profiles`).") var profile: PerfProfile?
    @Flag(help: "Skip the warm-up boot before the clean snapshot (saves 5–15 min; every reset then replays first-boot jobs).") var noWarmSnapshot = false

    @Option(help: "Lift a soft cap: cpu, memory, disk, display, non-apfs-disks. Repeatable.") var override: [String] = []
    @Flag(help: "Keep the installer after creating (faster next create).") var keepIpsw = false
    @Flag(help: "Show what would be created without creating anything.") var dryRun = false
    @Option(help: "Copy an existing VM instead of installing: NAME or NAME:SNAPSHOT (like `vmac clone`, plus the hardware, display, profile, network, share and region options).") var from: String?

    @OptionGroup var globals: JSONOption

    @MainActor
    func run() async throws {
        try await handle(json: globals.json) {
            if let f = from {
                let t0 = Date()
                let dry = DryRunLog(json: globals.json && dryRun)
                let b = try CreateFrom.run(self, from: f, log: { dryRun ? dry.add($0) : Output.err($0) })
                guard !dryRun else { return dry.finish() }
                if globals.json { Output.json(["path": b.root.path, "name": name]); return }
                print("""
                created \(name) from \(f) in \(Int(Date().timeIntervalSince(t0).rounded())) s: \(b.root.path)
                  same account and password as the source; host name and region apply at its first start
                  start it:  vmac start --vm \(b.root.path)
                """)
                return
            }
            let parent = URL(fileURLWithPath: Paths.expandTilde(`in` ?? FileManager.default.currentDirectoryPath))
            var req = Creator.Request(name: name, parent: parent)
            req.ipsw = macos
            req.cpu = cpu
            req.memory = memory
            req.disk = disk ?? .gib(64)
            req.data = try dataDisks.map(Self.parseData)
            req.drives = drives?.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            req.driveOrder = try driveOrder.map(DriveSort.parse)
            req.display = display
            req.password = password ?? ProcessInfo.processInfo.environment[CreateOptions.passwordEnv].flatMap { $0.isEmpty ? nil : $0 }
            req.fullName = fullName
            req.sudoNoPassword = sudoNopasswd
            var region = RegionSpec()
            if let v = locale { region.locale = v }
            if let v = language { region.languages = v.split(separator: ",").map(String.init) }
            if let v = timezone { region.timezone = v }
            if let v = keyboardLayout { region.keyboardLayouts = v.split(separator: ",").map(String.init) }
            if let v = units { region.units = v }
            region.hostname = hostname
            req.region = region
            req.appearance = appearance
            req.automationDefaults = !noAutomationDefaults
            req.network = network ?? .vmac
            try Self.applyNet(self, to: &req.netRules)
            req.shares = try share.map(Self.parseShare)
            req.audio = noAudio ? false : nil
            req.profile = profile ?? .balanced
            req.warmSnapshot = !noWarmSnapshot
            req.keepIPSW = keepIpsw
            req.dryRun = dryRun
            for o in override { try req.overrides.enable(o) }

            let started = Date()
            let dry = DryRunLog(json: globals.json && dryRun)
            let bundle = try await Creator(log: { dryRun ? dry.add($0) : Output.err($0) }).create(req)
            guard !dryRun else { return dry.finish() }
            let mins = Int(Date().timeIntervalSince(started) / 60)
            if globals.json {
                Output.json(["path": bundle.root.path, "name": name])
            } else {
                print("""
                created \(name) in \(mins) min: \(bundle.root.path)
                  user: admin   password: see \(bundle.credentialsURL.lastPathComponent)
                  start it:  vmac start --vm \(bundle.root.path) --window
                """)
            }
        }
    }

    /// --allow / --block / --forward, in the canonical spelling.
    static func applyNet(_ c: Create, to n: inout NetworkSpec) throws {
        for a in c.allow { let r = try NetPolicy.normalize(a); n.block.removeAll { $0 == r }; if !n.allow.contains(r) { n.allow.append(r) } }
        for b in c.block { let r = try NetPolicy.normalize(b); n.allow.removeAll { $0 == r }; if !n.block.contains(r) { n.block.append(r) } }
        for f in c.forward {
            let p = try PortForward.parse(f)
            n.forward.removeAll { (try? PortForward.parse($0)).map { $0.bind == p.bind && $0.hostPort == p.hostPort } ?? false }
            n.forward.append(p.description)
        }
        if (c.network ?? n.mode) != .vmac, !(c.allow.isEmpty && c.block.isEmpty && c.forward.isEmpty) {
            Output.err("warning: --allow, --block and --forward only apply with --network vmac")
        }
    }

    static func parseData(_ s: String) throws -> DiskSpec {
        let parts = s.split(separator: "@", maxSplits: 1).map(String.init)
        guard let size = ByteSize(parsing: parts[0]) else { throw VMacError(.usage, "bad data disk '\(s)' (use SIZE[@DRIVE], e.g. 200G@ed256gb)") }
        return DiskSpec(size: size, drive: parts.count > 1 ? parts[1] : "auto", label: "VMac Data")
    }

    static func parseShare(_ s: String) throws -> ShareSpec {
        var path = s, rw = false
        if s.hasSuffix(":rw") { path = String(s.dropLast(3)); rw = true } else if s.hasSuffix(":ro") { path = String(s.dropLast(3)) }
        let expanded = Paths.expandTilde(path)
        guard FileManager.default.fileExists(atPath: expanded) else { throw VMacError(.usage, "share path doesn't exist: \(expanded)") }
        return ShareSpec(host: expanded, name: URL(fileURLWithPath: expanded).lastPathComponent, readOnly: !rw)
    }
}
