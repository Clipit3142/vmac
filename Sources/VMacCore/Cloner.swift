import Foundation
import Darwin

/// `vmac clone` and `vmac create --from` (PLAN.md §6): a new VM from an existing one or one of its snapshots,
/// in minutes instead of a fresh install. Disks on the same drive as the source become APFS clones (instant,
/// sharing blocks until either side writes); on another drive they're copied sparsely. The clone gets its own
/// machine identifier (two VMs with one ID can't run together), MAC address, API token, VM UUID and host name,
/// and a `clean` snapshot of its own. The guest picks up the new host name at its first boot (a guest step).
@MainActor
public struct Cloner {
    public struct Request: Sendable {
        public var source: VMBundle
        public var name: String
        public var parent: URL
        /// Clone this snapshot of the source instead of its current disks (works while the source runs).
        public var snapshot: String?
        /// Put the clone's disks on this drive instead of next to the source's (copies instead of cloning).
        public var drive: String?
        public var overrides = Overrides()
        public var dryRun = false
        public init(source: VMBundle, name: String, parent: URL) { self.source = source; self.name = name; self.parent = parent }
    }

    public struct Plan: Sendable {
        public struct Disk: Sendable { public var name: String; public var from: URL; public var spec: DiskSpec; public var drive: Drive; public var clone: Bool; public var used: ByteSize }
        public var root: URL
        public var config: VMConfig
        public var disks: [Disk]
        public var aux: URL
        /// Source data disks left out (added after the cloned snapshot).
        public var skipped: [String] = []
    }

    public var log: @MainActor (String) -> Void
    public init(log: @escaping @MainActor (String) -> Void) { self.log = log }

    /// Works out what goes where, checking state and space, without touching anything.
    public func plan(_ r: Request) throws -> Plan {
        try Creator.validateName(r.name)
        let src = r.source
        let srcCfg = try src.loadConfig()
        let root = r.parent.appendingPathComponent(r.name).standardizedFileURL
        if FileManager.default.fileExists(atPath: root.path),
           !((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).filter({ $0 != ".DS_Store" }).isEmpty {
            throw VMacError(.usage, "\(root.path) already exists and isn't empty")
        }
        guard src.isInstalled else { throw VMacError(.wrongState, "\(srcCfg.name) was never installed, so there's nothing to clone") }
        if let s = r.snapshot {
            guard Snapshots(src).list().contains(s) else {
                throw VMacError(.notFound, "\(srcCfg.name) has no snapshot '\(s)'", hint: "see `vmac snapshot list --vm \(src.root.path)`")
            }
        } else {
            guard src.runningPID == nil else {
                throw VMacError(.wrongState, "\(srcCfg.name) is running; clone one of its snapshots or stop it first",
                                hint: "vmac clone \(srcCfg.name) \(r.name) --snapshot clean")
            }
            guard !src.hasSavedState else {
                throw VMacError(.wrongState, "\(srcCfg.name) is suspended, so its disks are mid-session; clone a snapshot or shut it down first",
                                hint: "vmac clone \(srcCfg.name) \(r.name) --snapshot clean   (or `vmac start`, then `vmac stop --shutdown`)")
            }
        }

        let drives = DriveScanner.scan(bench: StoragePool.load().bench)
        guard let home = DriveScanner.drive(containing: r.parent, in: drives) else {
            throw VMacError(.storage, "can't tell which drive \(r.parent.path) is on")
        }
        guard home.ownersEnabled else {
            throw VMacError(.storage, "\(home.name) ignores file ownership, so the VM's password file couldn't be protected there",
                            hint: "put the clone's folder on your internal drive (its disks can still go elsewhere with --drive)")
        }
        var forced: Drive?
        if let d = r.drive {
            guard let m = StoragePool.match(d, in: drives) else { throw VMacError(.notFound, "no drive '\(d)'", hint: "see `vmac storage list`") }
            guard m.eligibility(overrides: r.overrides) == .vmDisks else { throw VMacError(.storage, "\(m.name) can't hold VM disks (needs local, writable APFS)") }
            forced = m
        }

        var cfg = srcCfg
        cfg.name = r.name
        cfg.uuid = UUID()
        cfg.network.mac = MachineBuilder.randomMAC()
        if cfg.region.hostname == nil || cfg.region.hostname == srcCfg.name { cfg.region.hostname = r.name }
        cfg.overrides.disk = cfg.overrides.disk || r.overrides.disk

        var disks: [Plan.Disk] = []
        var need: [String: ByteSize] = [:]
        var skipped: [String] = []
        var keptData: [DiskSpec] = []
        let specs = [("boot", cfg.storage.boot)] + cfg.storage.data.enumerated().map { ("data-\($0.offset + 1)", $0.element) }
        for (i, (name, spec)) in specs.enumerated() {
            let live = try src.resolve(spec, drives: drives)
            let from = r.snapshot.map { live.deletingLastPathComponent().appendingPathComponent("snapshots/\($0)/\(live.lastPathComponent)") } ?? live
            guard FileManager.default.fileExists(atPath: from.path) else {
                // A data disk added after the snapshot: the snapshot's system never knew it, so leave it out.
                if r.snapshot != nil && i > 0 { skipped.append(name); continue }
                throw VMacError(.storage, "disk image missing: \(from.path)")
            }
            guard let at = DriveScanner.drive(containing: from, in: drives) else { throw VMacError(.storage, "can't find the drive holding \(from.path)") }
            let target = forced ?? at
            var newSpec = spec
            newSpec.place(on: target, home: home, vmUUID: cfg.uuid, fileName: i == 0 ? "boot.img" : "data-\(keptData.count + 1).img")
            let clone = target.volumeUUID == at.volumeUUID
            let used = DiskMover.allocated(from)
            if !clone { need[target.volumeUUID, default: ByteSize(bytes: 0)] = need[target.volumeUUID, default: ByteSize(bytes: 0)] + used }
            disks.append(.init(name: i == 0 ? name : "data-\(keptData.count + 1)", from: from, spec: newSpec, drive: target, clone: clone, used: used))
            if i == 0 { cfg.storage.boot = newSpec } else { keptData.append(newSpec) }
        }
        cfg.storage.data = keptData
        for (uuid, bytes) in need {
            guard let d = drives.first(where: { $0.volumeUUID == uuid }) else { continue }
            if bytes > d.usable && !cfg.overrides.disk {
                throw VMacError(.capExceeded, "copying the disks needs \(bytes) on \(d.name), which has \(d.usable) usable (free minus \(d.reserve) reserve)",
                                hint: "free some space, clone to the source's drive (instant), or add --override disk")
            }
        }
        let aux = r.snapshot.map { src.snapshotsDir.appendingPathComponent("\($0)/aux.img") } ?? src.auxURL
        return Plan(root: root, config: cfg, disks: disks, aux: aux, skipped: skipped)
    }

    public func clone(_ r: Request) throws -> VMBundle {
        let p = try plan(r)
        let srcName = (try? r.source.loadConfig().name) ?? r.source.root.lastPathComponent
        for d in p.disks {
            log("  \(d.name): \(d.clone ? "clone" : "copy \(d.used)") on \(d.drive.name)")
        }
        if !p.skipped.isEmpty {
            log("  left out \(p.skipped.joined(separator: ", ")): added after snapshot '\(r.snapshot ?? "")' (add new ones with `vmac disk add`)")
        }
        let b = VMBundle(root: p.root)
        if r.dryRun {
            log("dry run: would clone \(srcName)\(r.snapshot.map { " (snapshot \($0))" } ?? "") to \(p.root.path)")
            return b
        }

        let fm = FileManager.default
        let rootExisted = fm.fileExists(atPath: p.root.path)
        var made: [URL] = []
        do {
            try fm.createDirectory(at: b.sshDir, withIntermediateDirectories: true)
            made.append(b.dotDir)
            // Identity: same hardware model, new machine ID; the aux storage (NVRAM) goes along.
            try fm.copyItem(at: r.source.hardwareModelURL, to: b.hardwareModelURL)
            try MachineBuilder.regenerateMachineID(b)
            if (try? Snapshots.clone(p.aux, to: b.auxURL)) == nil { try fm.copyItem(at: p.aux, to: b.auxURL) }
            for m in [b.installMarkerURL, b.provisionedMarkerURL] { try Data().write(to: m) }
            // Same account and SSH key (the guest already trusts it); a new API token.
            var creds = try Credentials.load(r.source)
            creds.apiToken = Credentials.generatePassword(length: 32)
            try creds.save(b)
            for f in ["id_ed25519", "id_ed25519.pub", "known_hosts"] {
                let s = r.source.sshDir.appendingPathComponent(f)
                if fm.fileExists(atPath: s.path) { try fm.copyItem(at: s, to: b.sshDir.appendingPathComponent(f)) }
            }
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: b.sshKeyURL.path)

            let drives = DriveScanner.scan()
            for d in p.disks {
                let dst = try b.resolve(d.spec, drives: drives)
                try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                made.append(d.spec.volumeUUID == nil ? dst : dst.deletingLastPathComponent())
                if d.clone {
                    try Snapshots.clone(d.from, to: dst)
                } else {
                    let bar = ProgressPrinter(label: "copy \(d.name)")
                    try DiskMover.sparseCopy(from: d.from, to: dst) { done, total in
                        if total > 0 { MainActor.assumeIsolated { bar.update(Double(done) / Double(total)) } }
                    }
                    bar.finish()
                }
                if d.spec.volumeUUID != nil {
                    try? JSONFile.write(["vm": p.root.path, "name": p.config.name], to: dst.deletingLastPathComponent().appendingPathComponent("owner.json"))
                }
                _ = try? Shell.run("/usr/bin/tmutil", ["addexclusion", dst.path])
            }
            try p.config.save(to: p.root)
            try GuestTasks.add(GuestTasks(setup: true), to: b)
            try Snapshots(b).create("clean", cfg: p.config, drives: drives)
            var reg = Registry.load()
            reg.register(p.config, at: p.root)
            try reg.save()
        } catch {
            for u in made.reversed() { try? fm.removeItem(at: u) }
            for u in [b.configURL, b.credentialsURL] { try? fm.removeItem(at: u) }
            if !rootExisted { try? fm.removeItem(at: p.root) }
            throw error
        }
        return b
    }
}
