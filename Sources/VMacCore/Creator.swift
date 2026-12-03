import Foundation
import Virtualization

/// `vmac create`: folder → installer → install → first boot with provisioning → setup → clean snapshot.
@MainActor
public struct Creator {
    public struct Request: Sendable {
        public var name: String
        public var parent: URL
        public var ipsw: String = "latest"       // "latest", a build ("26B131"), or a .ipsw path
        public var cpu: Int?
        public var memory: ByteSize?
        public var disk: ByteSize = .gib(64)
        public var data: [DiskSpec] = []
        public var drives: [String]?
        public var display: Resolution?
        public var password: String?
        public var fullName: String?
        public var sudoNoPassword = false
        public var region = RegionSpec()
        public var network: NetworkMode = .vmac
        /// allow / block / forward for `network: vmac` (mode and MAC come from `network` and a fresh address).
        public var netRules = NetworkSpec()
        public var shares: [ShareSpec] = []
        public var audio: Bool?                  // nil = what the profile says
        public var profile: PerfProfile = .balanced
        public var warmSnapshot = true
        public var appearance: String?
        public var automationDefaults = true
        public var keepIPSW = false
        public var overrides = Overrides()
        public var dryRun = false
        /// Sort the drives (the `drives` list, or the pool) before placing; the result becomes `storage.drives`.
        public var driveOrder: DriveSort?

        public init(name: String, parent: URL) { self.name = name; self.parent = parent }
    }

    public var log: @MainActor (String) -> Void
    public init(log: @escaping @MainActor (String) -> Void) { self.log = log }

    public func create(_ req: Request) async throws -> VMBundle {
        try Self.validateName(req.name)
        let root = req.parent.appendingPathComponent(req.name).standardizedFileURL
        let bundle = VMBundle(root: root)
        if FileManager.default.fileExists(atPath: root.path) {
            let items = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            guard items.filter({ $0 != ".DS_Store" }).isEmpty else {
                throw VMacError(.usage, "\(root.path) already exists and isn't empty")
            }
        }

        let pool = StoragePool.load()
        var drives = DriveScanner.scan(bench: pool.bench)

        // The VM folder holds credentials.json: it must be on a volume that enforces file permissions.
        guard let homeDrive = DriveScanner.drive(containing: req.parent, in: drives) else {
            throw VMacError(.storage, "can't tell which drive \(req.parent.path) is on")
        }
        guard homeDrive.ownersEnabled else {
            throw VMacError(.storage, "\(homeDrive.name) ignores file ownership, so the VM's password file couldn't be protected there",
                            hint: "create the VM folder on your internal drive (disks still go on the fastest pooled drive), or run: sudo diskutil enableOwnership \(homeDrive.mountPath)")
        }

        // Installer: an explicit file, a cached build, or a download.
        log("checking macOS installer…")
        var ipswURL: URL?
        var remote: IPSW.Remote?
        let cached = IPSW.cached(drives: drives)
        if req.ipsw.hasSuffix(".ipsw") {
            let u = URL(fileURLWithPath: Paths.expandTilde(req.ipsw))
            guard FileManager.default.fileExists(atPath: u.path) else { throw VMacError(.notFound, "no installer at \(u.path)") }
            ipswURL = u
        } else if req.ipsw != "latest", let c = cached.first(where: { $0.build == req.ipsw }) {
            ipswURL = c.url
        } else {
            do {
                let r = try await IPSW.latest()
                remote = r
                if req.ipsw != "latest" && req.ipsw != r.build {
                    throw VMacError(.usage, "build \(req.ipsw) isn't cached and only the latest (\(r.build)) can be downloaded in v1")
                }
                ipswURL = cached.first(where: { $0.build == r.build })?.url
            } catch let e as VMacError where e.kind == .usage {
                throw e
            } catch {
                // Offline: fall back to the newest cached installer.
                guard let c = cached.sorted(by: { $0.build > $1.build }).first else { throw error }
                log("catalog unreachable; using cached \(c.build)")
                ipswURL = c.url
            }
        }

        // Requirements come from the image itself (the file when we have it, else the catalog).
        var hardwareModel: VZMacHardwareModel?
        var minCPU = remote?.minCPU ?? 2
        var minMem = remote?.minMemory ?? .gib(4)
        if let u = ipswURL {
            let img: VZMacOSRestoreImage
            do { img = try await VZMacOSRestoreImage.image(from: u) } catch {
                throw VMacError(.virtualization, "\(u.lastPathComponent) isn't a usable restore image: \(error.localizedDescription)")
            }
            guard let reqs = img.mostFeaturefulSupportedConfiguration else {
                throw VMacError(.virtualization, "macOS \(img.buildVersion) can't run on this Mac")
            }
            guard img.operatingSystemVersion.majorVersion >= 27 else {
                throw VMacError(.usage, "macOS \(img.operatingSystemVersion.majorVersion) guests can't be set up automatically; vmac v1 needs macOS 27 or later")
            }
            hardwareModel = reqs.hardwareModel
            minCPU = reqs.minimumSupportedCPUCount
            minMem = ByteSize(bytes: reqs.minimumSupportedMemorySize)
        }

        // Resources and caps.
        let caps = Caps(memoryInUse: RunningVMs.memoryInUse())
        var cfg = VMConfig(name: req.name)
        cfg.cpu = req.cpu ?? max(minCPU, caps.defaultCPU)
        cfg.memory = req.memory ?? max(minMem, caps.defaultMemory)
        cfg.apply(profile: req.profile)   // explicit flags below win over the profile's values
        if let d = req.display {
            if d.isNative, let s = caps.host.largestScreen {
                cfg.display.width = s.width; cfg.display.height = s.height
                cfg.display.autoResize = true
            } else if !d.isNative {
                cfg.display.width = d.width; cfg.display.height = d.height
                if let p = d.ppi { cfg.display.ppi = p }
            }
        }
        cfg.overrides = req.overrides
        let check = caps.check(cpu: cfg.cpu, memory: cfg.memory, display: cfg.display,
                               minCPU: minCPU, minMemory: minMem, overrides: cfg.overrides)
        if let first = check.errors.first { throw first.asError }
        check.warnings.forEach { log("warning: \($0)") }

        // Where everything goes.
        // Drives in priority order: the boot disk goes on the first with room, overflow on the next ones.
        var candidates = try pool.candidates(from: drives, selectors: req.drives, overrides: cfg.overrides)
        if let order = req.driveOrder { candidates = order.sorted(candidates) }
        if req.drives?.isEmpty == false || req.driveOrder != nil {
            cfg.storage.drives = candidates.map(DriveRef.init)
            cfg.storage.driveMode = .custom
            log("drive order: \(candidates.map(\.name).joined(separator: " → "))")
        }
        let placement = try Placer.plan(requested: req.disk, explicitData: req.data,
                                        ipswNeeded: ipswURL == nil ? (remote?.size ?? .gib(26)) : nil,
                                        candidates: candidates, allDrives: drives, overrides: cfg.overrides)
        log("placement:\n\(placement)")
        placement.warnings.forEach { log("note: \($0)") }

        cfg.network.allow = req.netRules.allow
        cfg.network.block = req.netRules.block
        cfg.network.forward = req.netRules.forward
        cfg.network.mode = req.network
        cfg.network.mac = MachineBuilder.randomMAC()
        cfg.shares = req.shares
        if let a = req.audio { cfg.audio.output = a }
        cfg.user.fullName = req.fullName ?? "Admin"
        cfg.user.sudoNoPassword = req.sudoNoPassword
        cfg.region = req.region
        if cfg.region.hostname == nil { cfg.region.hostname = req.name }
        if let a = req.appearance { cfg.guest.appearance = a }
        cfg.guest.automationDefaults = req.automationDefaults
        cfg.storage.boot = diskSpec(placement.boot, homeDrive: homeDrive, vm: cfg, fileName: "boot.img")
        cfg.storage.data = placement.data.enumerated().map { i, item in
            diskSpec(item, homeDrive: homeDrive, vm: cfg, fileName: "data-\(i + 1).img")
        }
        // External drives (USB especially) are slow to complete full flushes; plain fsync is much faster and
        // only risks the last few seconds of guest writes on a sudden host power loss.
        if !placement.boot.drive.isInternal {
            cfg.storage.sync = .fsync
            log("note: boot disk is on an external drive, so disk sync is 'fsync' for speed (`vmac config set storage.sync=full` for maximum safety)")
        }

        cfg.performance.warmSnapshot = req.warmSnapshot
        cfg.relabelProfile()

        if req.dryRun {
            log("dry run: would create \(root.path) with \(cfg.cpu) CPU, \(cfg.memory) RAM, \(cfg.display.width)x\(cfg.display.height)@\(cfg.display.ppi), profile \(cfg.performance.profile.rawValue)")
            return bundle
        }

        // Folder, config, credentials, key.
        try FileManager.default.createDirectory(at: bundle.dotDir, withIntermediateDirectories: true)
        let creds = Credentials(username: cfg.user.username,
                                password: req.password ?? Credentials.generatePassword(),
                                sshPrivateKey: ".vmac/ssh/id_ed25519",
                                apiToken: Credentials.generatePassword(length: 32))
        try creds.save(bundle)
        try Credentials.makeSSHKey(at: bundle.sshKeyURL, comment: "vmac-\(cfg.name)")
        try cfg.save(to: root)
        var registry = Registry.load()
        registry.register(cfg, at: root)
        try registry.save()

        // Download if needed.
        if ipswURL == nil, let r = remote, let target = placement.ipsw?.drive {
            log("downloading macOS \(r.version) (\(r.build), \(r.size.map(\.description) ?? "?")) to \(target.name)…")
            ipswURL = try IPSW.download(r, to: target)
            drives = DriveScanner.scan(bench: pool.bench)
            let img = try await VZMacOSRestoreImage.image(from: ipswURL!)
            hardwareModel = img.mostFeaturefulSupportedConfiguration?.hardwareModel
        }
        guard let ipsw = ipswURL, let hw = hardwareModel else { throw VMacError(.virtualization, "no installer available") }

        // Platform identity and disks.
        try MachineBuilder.createPlatform(bundle, hardwareModel: hw)
        for spec in [cfg.storage.boot] + cfg.storage.data {
            let url = try bundle.resolve(spec, drives: drives)
            try MachineBuilder.createSparseDisk(at: url, size: spec.size)
            if spec.volumeUUID != nil {
                try? JSONFile.write(["vm": root.path, "name": cfg.name], to: url.deletingLastPathComponent().appendingPathComponent("owner.json"))
            }
        }

        // Install.
        try await install(bundle: bundle, cfg: cfg, drives: drives, ipsw: ipsw)
        try Data().write(to: bundle.installMarkerURL)

        // First boot: provisioning creates the account, then setup applies region + defaults over SSH.
        try await provision(bundle: bundle, cfg: cfg, creds: creds, drives: drives)
        try Data().write(to: bundle.provisionedMarkerURL)

        if cfg.performance.warmSnapshot && GuestSSH.supported(cfg) {
            try await warmUp(bundle: bundle, cfg: cfg, creds: creds, drives: drives)
        }

        log("taking 'clean' snapshot…")
        try Snapshots(bundle).create("clean", cfg: cfg, drives: drives)

        if !req.keepIPSW, !req.ipsw.hasSuffix(".ipsw") {
            try? FileManager.default.removeItem(at: ipsw)
            log("deleted installer (pass --keep-ipsw to keep it for the next VM)")
        }
        return bundle
    }

    func diskSpec(_ item: Placement.Item, homeDrive: Drive, vm: VMConfig, fileName: String) -> DiskSpec {
        var spec = DiskSpec(size: item.size, drive: item.drive.name, label: item.label)
        spec.place(on: item.drive, home: homeDrive, vmUUID: vm.uuid, fileName: fileName)
        return spec
    }

    func install(bundle: VMBundle, cfg: VMConfig, drives: [Drive], ipsw: URL) async throws {
        log("installing macOS (10–30 minutes)…")
        let runner = try VMRunner(bundle: bundle, config: cfg, drives: drives)
        let installer = VZMacOSInstaller(virtualMachine: runner.vm, restoringFromImageAt: ipsw)
        let progress = ProgressPrinter(label: "install")
        let obs = installer.progress.observe(\.fractionCompleted, options: [.new]) { p, _ in
            let f = p.fractionCompleted
            Task { @MainActor in progress.update(f) }
        }
        defer { obs.invalidate() }
        do { try await installer.install() } catch {
            throw VMacError(.virtualization, "macOS install failed: \(error.localizedDescription)")
        }
        progress.finish()
        if runner.vm.canStop { try? await runner.vm.stop() }
    }

    func provision(bundle: VMBundle, cfg: VMConfig, creds: Credentials, drives: [Drive]) async throws {
        log("first boot: creating user '\(cfg.user.username)'…")
        let runner = try VMRunner(bundle: bundle, config: cfg, drives: drives)
        let p = VZMacGuestProvisioningOptions()
        p.username = cfg.user.username
        p.fullName = cfg.user.fullName
        p.password = creds.password
        p.logsInAutomatically = cfg.user.autoLogin
        p.enablesRemoteLogin = true   // needed for setup; vmac-agent will take over later
        try await runner.start(provisioning: p)

        guard GuestSSH.supported(cfg) else {
            log("note: network mode \(cfg.network.mode.rawValue): skipping SSH setup (region settings need vmac-agent, coming later)")
            _ = await runner.waitUntilStopped(timeout: 600)
            return
        }
        if !runner.networkProblems.isEmpty { log("network: \(runner.networkProblems.joined(separator: "; "))") }

        // Wait for SSH.
        let deadline = Date().addingTimeInterval(20 * 60)
        var found: GuestSSH?
        while Date() < deadline {
            if !runner.isRunning { throw VMacError(.virtualization, "VM stopped during first boot: \(runner.stopError?.localizedDescription ?? "guest shut down")") }
            if let s = GuestSSH.endpoint(bundle, cfg, username: cfg.user.username), s.isUp() { found = s; break }
            try await Task.sleep(for: .seconds(3))
        }
        guard let ssh = found else {
            await runner.forceStop()
            throw VMacError(.timeout, "the guest didn't open SSH within 20 minutes", hint: "check \(bundle.root.path) with `vmac start --window`")
        }
        log("guest is up\(ssh.proxySocket == nil ? " at \(ssh.host)" : ""); installing SSH key…")
        // sshd can accept connections slightly before accounts are ready; retry briefly.
        var lastError: Error?
        for _ in 0..<20 {
            do { try ssh.installKey(password: creds.password); lastError = nil; break } catch { lastError = error }
            try await Task.sleep(for: .seconds(3))
        }
        if let e = lastError { await runner.forceStop(); throw e }

        log("applying region and guest settings…")
        let script = (cfg.storage.data.isEmpty ? "" : GuestTasks.diskScript(cfg, format: true, grow: false)) + GuestSetupScript.make(cfg)
        let r = try ssh.runAsRoot(script: script, password: creds.password)
        for line in r.stdout.split(separator: "\n") { log("  \(line)") }
        if r.status != 0 { log("warning: setup script exited \(r.status): \(r.stderr)") }

        log("shutting down…")
        _ = try? ssh.run("sudo -S -p '' shutdown -h now", input: Data((creds.password + "\n").utf8))
        if !(await runner.waitUntilStopped(timeout: 180)) {
            log("guest didn't shut down in time; forcing stop")
            await runner.forceStop()
        }
    }

    /// B1 (PLAN.md §12b): one more boot after setup, waiting until the guest's first-boot jobs quiet down, so
    /// the `clean` snapshot (and every `vmac reset`) starts from a settled system instead of replaying them.
    func warmUp(bundle: VMBundle, cfg: VMConfig, creds: Credentials, drives: [Drive]) async throws {
        log("warm-up boot: letting first-boot jobs settle before the clean snapshot (up to 15 min)…")
        let runner = try VMRunner(bundle: bundle, config: cfg, drives: drives)
        let t0 = Date()
        try await runner.start()
        func elapsed() -> Int { Int(Date().timeIntervalSince(t0)) }
        let deadline = Date().addingTimeInterval(15 * 60)
        var ssh: GuestSSH?
        while ssh == nil, Date() < deadline {
            if !runner.isRunning { throw VMacError(.virtualization, "VM stopped during the warm-up boot") }
            if let s = GuestSSH.endpoint(bundle, cfg, username: cfg.user.username), s.isUp() {
                if (try? s.run("pgrep -x Dock && pgrep -x Finder"))?.status == 0 { ssh = s }
            }
            if ssh == nil { try await Task.sleep(for: .seconds(3)) }
        }
        guard let ssh else {
            log("note: the warm-up boot didn't reach the desktop; snapshotting without it")
            await runner.forceStop()
            return
        }
        log("  desktop after \(elapsed()) s")
        // Quiet = 1-minute load average under half the CPUs (at least 1.5) for four samples in a row (60 s).
        let quiet = max(1.5, Double(cfg.cpu) / 2)
        var calm = 0, lastLog = 0
        while Date() < deadline, calm < 4 {
            try await Task.sleep(for: .seconds(15))
            let out = (try? ssh.run("sysctl -n vm.loadavg"))?.stdout ?? ""
            let load = out.split(whereSeparator: { " {}\n".contains($0) }).compactMap { Double($0) }.first ?? .infinity
            calm = load < quiet ? calm + 1 : 0
            if elapsed() - lastLog >= 60, load.isFinite { log(String(format: "  load %.1f after %d s", load, elapsed())); lastLog = elapsed() }
        }
        log(calm >= 4 ? "  settled after \(elapsed()) s" : "  still busy after 15 min; snapshotting anyway")
        _ = try? ssh.run("sudo -S -p '' shutdown -h now", input: Data((creds.password + "\n").utf8))
        if !(await runner.waitUntilStopped(timeout: 180)) {
            log("guest didn't shut down in time; forcing stop")
            await runner.forceStop()
        }
    }

    public static func validateName(_ name: String) throws {
        let ok = !name.isEmpty && name.count <= 63 && name.first!.isLetter
            && name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        guard ok else { throw VMacError(.usage, "VM names start with a letter and use letters, digits, - or _ (max 63)") }
    }
}

/// One-line progress bar for terminals; plain lines otherwise.
@MainActor
public final class ProgressPrinter {
    let label: String
    var lastPct = -1
    let tty = isatty(STDERR_FILENO) != 0
    public init(label: String) { self.label = label }

    public func update(_ f: Double) {
        let pct = Int(f * 100)
        guard pct != lastPct else { return }
        lastPct = pct
        if tty {
            let width = 30, filled = Int(f * Double(width))
            let bar = String(repeating: "█", count: filled) + String(repeating: "░", count: width - filled)
            FileHandle.standardError.write(Data("\r\(label) \(bar) \(pct)%".utf8))
        } else if pct % 10 == 0 {
            FileHandle.standardError.write(Data("\(label) \(pct)%\n".utf8))
        }
    }

    public func finish() { if tty { FileHandle.standardError.write(Data("\n".utf8)) } }
}

/// Memory promised to VMs whose host process is alive (for caps).
public enum RunningVMs {
    public static func memoryInUse() -> ByteSize {
        Registry.load().live.reduce(ByteSize(bytes: 0)) { sum, e in
            let b = VMBundle(root: URL(fileURLWithPath: e.path))
            guard b.runningPID != nil, let c = try? b.loadConfig() else { return sum }
            return sum + c.memory
        }
    }

    public static func count() -> Int {
        Registry.load().live.filter { VMBundle(root: URL(fileURLWithPath: $0.path)).runningPID != nil }.count
    }
}
