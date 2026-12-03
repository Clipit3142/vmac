import ArgumentParser
import Foundation
import VMacCore

// `vmac disk …`: where a VM's disks live, and moving them to another drive (PLAN.md §12b S1).

struct DiskCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "disk",
        abstract: "Show, add, grow, remove or move a VM's disks, and rank the drives new disks go on.",
        subcommands: [ListDisks.self, Add.self, Grow.self, Remove.self, Move.self, DrivesCmd.self], defaultSubcommand: ListDisks.self)

    /// Disk changes need the VM off: not running, and not suspended (a saved session expects the same disks).
    static func requireOff(_ b: VMBundle, _ c: VMConfig) throws {
        guard b.runningPID == nil else { throw VMacError(.wrongState, "stop \(c.name) first", hint: "vmac stop --shutdown") }
        guard !b.hasSavedState else {
            throw VMacError(.wrongState, "\(c.name) is suspended; its saved session expects the current disks",
                            hint: "`vmac start`, then `vmac stop --shutdown` (or `vmac start --discard-state` to drop the session)")
        }
    }

    /// "boot" or "data-N" → index into [boot] + data (0 = boot).
    static func index(of disk: String, in c: VMConfig) throws -> Int {
        let names = DiskMove.named(c).map(\.0)
        guard let i = names.firstIndex(of: disk) else { throw VMacError(.usage, "no disk '\(disk)'", hint: "one of: \(names.joined(separator: ", "))") }
        return i
    }

    struct DiskRow: Encodable {
        var disk: String, size: String, used: String, drive: String, kind: String, guest: String, path: String
    }

    struct ListDisks: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "List the VM's disks: size, space used and drive.")
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let b = try globals.bundle()
                let c = try b.loadConfig()
                let drives = DriveScanner.scan()
                let labels = c.storage.guestLabels
                let rows = DiskMove.named(c).enumerated().map { n, item -> DiskRow in
                    let (name, spec) = item
                    let url = try? b.resolve(spec, drives: drives)
                    let d = url.flatMap { DriveScanner.drive(containing: $0, in: drives) }
                    return DiskRow(disk: name, size: "\(spec.size)", used: url.map { "\(DiskMover.allocated($0))" } ?? "-",
                                   drive: d?.name ?? "\(spec.drive) (not connected)", kind: d?.kindLabel ?? "-",
                                   guest: n == 0 ? "Macintosh HD" : "/Volumes/\(labels[n - 1])",
                                   path: url.map { Paths.tildify($0.path) } ?? "-")
                }
                if globals.json { Output.json(rows); return }
                Output.table(rows.map { [$0.disk, $0.size, $0.used, $0.drive, $0.kind, $0.guest, $0.path] },
                             header: ["DISK", "SIZE", "USED", "DRIVE", "KIND", "IN GUEST", "PATH"])
                let pending = GuestTasks.load(b)
                if !pending.isEmpty { print("\nguest steps at the next start: \(pending.names.joined(separator: ", "))") }
            }
        }
    }

    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Add a data disk (a separate volume in the guest, linked as ~/Storage).",
            discussion: """
            The VM must be off. The image is sparse: it only takes space as the guest writes. The guest formats it
            as APFS at its next start and links it into the admin's home folder (~/Storage, ~/Storage 2, …).
              vmac disk add 100G
              vmac disk add 200G --drive ed256gb --label Builds
            """)
        @Argument(help: "Size, e.g. 100G.") var size: ByteSize
        @Option(name: .long, help: "Drive: a name from `vmac storage list`, a volume UUID, or 'internal' (default: the first of the VM's drives with room, see `vmac disk drives`).") var drive: String?
        @Option(name: .long, help: "Volume name in the guest (default: VMac Data, VMac Data 2, …).") var label: String?
        @Option(name: .long, help: "Lift a cap: disk (bigger than the drive's usable space).") var override: [String] = []
        @OptionGroup var globals: Globals

        func run() throws {
            try runSync(json: globals.json) {
                let b = try globals.bundle()
                var c = try b.loadConfig()
                try DiskCmd.requireOff(b, c)
                guard size >= .gib(1) else { throw VMacError(.usage, "a data disk needs at least 1G") }
                for o in override { try c.overrides.enable(o) }
                let pool = StoragePool.load()
                let drives = DriveScanner.scan(bench: pool.bench)
                guard let home = DriveScanner.drive(containing: b.root, in: drives) else { throw VMacError(.storage, "can't tell which drive the VM folder is on") }
                let target: Drive
                if let d = drive {
                    guard let m = StoragePool.match(d, in: drives) else { throw VMacError(.notFound, "no drive '\(d)'", hint: "see `vmac storage list`") }
                    guard m.eligibility(overrides: c.overrides) == .vmDisks else { throw VMacError(.storage, "\(m.name) can't hold VM disks (needs local, writable APFS)") }
                    target = m
                } else {
                    // This VM's drives in priority order: the first with room wins.
                    if c.storage.hasNoDrives {
                        throw VMacError(.storage, "this VM has no drives selected", hint: "add one with `vmac disk drives add`, or pass --drive")
                    }
                    let ok = pool.ranked(for: c.storage, drives: drives).filter { $0.eligibility(overrides: c.overrides) == .vmDisks }
                    guard let best = ok.first(where: { $0.usable >= size }) ?? (c.overrides.disk ? ok.first : nil) else {
                        throw VMacError(.capExceeded, "none of this VM's drives has \(size) usable",
                                        hint: Placer.spaceHint(ok) + "; add a drive with `vmac disk drives add`, or add --override disk")
                    }
                    target = best
                }
                if size > target.usable && !c.overrides.disk {
                    throw VMacError(.capExceeded, "\(size) exceeds the \(target.usable) usable on \(target.name) (free space minus \(target.reserve) reserve)",
                                    hint: "use a smaller size, another drive, or add --override disk")
                }
                let n = c.storage.data.count + 1
                let existing = Set(c.storage.guestLabels)
                var name = label ?? (n == 1 ? "VMac Data" : "VMac Data \(n)")
                if label == nil { var k = n; while existing.contains(name) { k += 1; name = "VMac Data \(k)" } }
                guard !existing.contains(name) else { throw VMacError(.usage, "another data disk is already called '\(name)'") }
                guard !name.isEmpty, !name.contains("/"), !name.contains(":") else { throw VMacError(.usage, "volume names can't be empty or contain / or :") }

                var spec = DiskSpec(size: size, drive: target.name, label: name)
                var file = "data-\(n).img"
                var k = n
                while true {
                    spec.place(on: target, home: home, vmUUID: c.uuid, fileName: file)
                    if !FileManager.default.fileExists(atPath: try b.resolve(spec, drives: drives).path) { break }
                    k += 1; file = "data-\(k).img"
                }
                let url = try b.resolve(spec, drives: drives)
                try MachineBuilder.createSparseDisk(at: url, size: size)
                if spec.volumeUUID != nil {
                    try? JSONFile.write(["vm": b.root.path, "name": c.name], to: url.deletingLastPathComponent().appendingPathComponent("owner.json"))
                }
                c.storage.data.append(spec)
                do { try c.save(to: b.root) } catch { try? FileManager.default.removeItem(at: url); throw error }
                try GuestTasks.add(GuestTasks(disks: true), to: b)
                let link = n == 1 ? "~/Storage" : "~/Storage \(n)"
                if globals.json { Output.json(["disk": "data-\(n)", "size": "\(size)", "drive": target.name, "volume": name]); return }
                print("added data-\(n): \(size) on \(target.name)")
                print("the guest formats it as \"\(name)\" at the next start (\(link))")
                if !Snapshots(b).list().isEmpty { print("note: existing snapshots don't include it; restoring one leaves this disk as it is") }
            }
        }
    }

    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove a data disk and delete its image (and its snapshots). Its contents are lost.")
        @Argument(help: "data-1, data-2… (see `vmac disk list`).") var disk: String
        @Flag(name: .long, help: "Don't ask for confirmation.") var yes = false
        @OptionGroup var globals: Globals

        @MainActor
        func run() async throws {
            try await handle(json: globals.json) {
                let b = try globals.bundle()
                var c = try b.loadConfig()
                try DiskCmd.requireOff(b, c)
                let i = try DiskCmd.index(of: disk, in: c)
                guard i > 0 else { throw VMacError(.usage, "the boot disk can't be removed") }
                let spec = c.storage.data[i - 1]
                let label = c.storage.guestLabels[i - 1]
                let drives = DriveScanner.scan()
                let url = try? b.resolve(spec, drives: drives)
                guard try Output.confirm("Delete \(disk) (\"\(label)\", \(spec.size)\(url.map { ", \(DiskMover.allocated($0)) used" } ?? "")) of \(c.name)? Its contents and snapshots are lost.",
                                         yes: yes, json: globals.json) else { return }
                c.storage.data.remove(at: i - 1)
                try c.save(to: b.root)
                try? GuestTasks.add(GuestTasks(disks: true), to: b)   // tidies its ~/Storage link in the guest
                if let u = url { DiskMove(bundle: b, cfg: c, verify: false, quiet: true).removeOld(u) }
                else { Output.err("note: drive '\(spec.drive)' isn't connected; its image stays there") }
                if globals.json { Output.json(["removed": disk]); return }
                print("removed \(disk) (\"\(label)\")")
            }
        }
    }

    struct Grow: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Make a disk bigger; the guest grows its volume into the new space at the next start.",
            discussion: """
            The VM must be off. On the boot disk, macOS's recovery partition sits at the end, so vmac moves it to the
            new end first (keeping it intact) and verifies the result; a copy-on-write backup of the image is put
            back if anything fails. Shrinking isn't supported. Snapshots keep the old size.
              vmac disk grow boot 96G
              vmac disk grow data-1 +50G
            """)
        @Argument(help: "boot, data-1, data-2…") var disk: String
        @Argument(help: "New size (96G) or how much to add (+32G).") var size: String
        @Option(name: .long, help: "Lift a cap: disk (bigger than the drive's usable space).") var override: [String] = []
        @OptionGroup var globals: Globals

        @MainActor
        func run() async throws {
            try await handle(json: globals.json) {
                let b = try globals.bundle()
                var c = try b.loadConfig()
                try DiskCmd.requireOff(b, c)
                for o in override { try c.overrides.enable(o) }
                let i = try DiskCmd.index(of: disk, in: c)
                var spec = i == 0 ? c.storage.boot : c.storage.data[i - 1]
                let relative = size.hasPrefix("+")
                guard let amount = ByteSize(parsing: relative ? String(size.dropFirst()) : size) else {
                    throw VMacError(.usage, "bad size '\(size)' (use 96G, or +32G to add)")
                }
                let drives = DriveScanner.scan()
                let url = try b.resolve(spec, drives: drives)
                let current = ByteSize(bytes: (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? spec.size.bytes)
                let target = relative ? current + amount : amount
                guard target > current else { throw VMacError(.usage, "\(disk) is already \(current); it can only grow (shrinking isn't supported)") }
                guard let d = DriveScanner.drive(containing: url, in: drives) else { throw VMacError(.storage, "can't find the drive holding \(url.path)") }
                // Same rule as creating: the guest could fill the whole disk, so it must fit the drive.
                let couldStillWrite = target - DiskMover.allocated(url)
                if couldStillWrite > d.usable && !c.overrides.disk {
                    throw VMacError(.capExceeded, "at \(target), \(disk) could take \(couldStillWrite) more, but \(d.name) has \(d.usable) usable (free minus \(d.reserve) reserve)",
                                    hint: "grow it less, move it to a roomier drive (`vmac disk move`), or add --override disk")
                }
                let layout = try DiskGrow.check(url)
                if !globals.json {
                    let what = layout.map { $0.partitions.last?.type == GPT.recoveryType ? "moving the recovery partition to the new end" : "updating the partition table" } ?? "unformatted, just enlarging"
                    Output.err("growing \(disk) from \(current) to \(target) (\(what))…")
                }
                let bar = ProgressPrinter(label: "recovery")
                let r = try DiskGrow.grow(url, to: target) { done, total in
                    if !globals.json && total > 0 { MainActor.assumeIsolated { bar.update(Double(done) / Double(total)) } }
                }
                if r.movedRecovery && !globals.json { bar.finish() }
                spec.size = ByteSize(bytes: (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? target.bytes)
                // --override applies to this check only; it isn't saved.
                var saved = try b.loadConfig()
                if i == 0 { saved.storage.boot = spec } else { saved.storage.data[i - 1] = spec }
                try saved.save(to: b.root)
                if r.partitioned { try GuestTasks.add(GuestTasks(grow: true), to: b) }
                if globals.json { Output.json(["disk": disk, "size": "\(spec.size)", "movedRecovery": "\(r.movedRecovery)"]); return }
                print("\(disk) is now \(spec.size)" + (r.partitioned ? "; the guest grows its volume into the new space at the next start" : ""))
                if !Snapshots(b).list().isEmpty { print("note: snapshots keep the old size; restoring one shrinks the disk back") }
            }
        }
    }

    struct Move: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Move disk images (and their snapshots) to another drive, e.g. the internal SSD.",
            discussion: """
            The VM must be stopped (not suspended). The copy keeps the image sparse, is verified, and only then
            replaces the old one. Snapshots move too and keep sharing space with the disk. A boot disk on the
            internal SSD is typically several times faster than on a USB drive (`vmac perf` suggests it).
              vmac disk move internal
              vmac disk move ed256gb --disk data-1
            """)
        @Argument(help: "Target drive: a name from `vmac storage list`, a volume UUID, or 'internal'.") var drive: String
        @Option(name: .long, help: "Which disk: boot (default), data-1, data-2…, or all.") var disk = "boot"
        @Flag(name: .long, help: "Skip reading the copy back to compare it (faster, less safe).") var noVerify = false
        @Flag(name: .long, help: "Keep the old image instead of deleting it.") var keepOld = false
        @Flag(name: .long, help: "Move even if the target has less free space than the vmac reserve afterwards.") var force = false
        @OptionGroup var globals: Globals

        @MainActor
        func run() async throws {
            try await handle(json: globals.json) {
                let b = try globals.bundle()
                var cfg = try b.loadConfig()
                guard b.runningPID == nil else { throw VMacError(.wrongState, "stop \(cfg.name) first", hint: "vmac stop --shutdown") }
                guard !b.hasSavedState else {
                    throw VMacError(.wrongState, "\(cfg.name) is suspended; its saved session refers to the current disk",
                                    hint: "`vmac start`, then `vmac stop --shutdown`, then move")
                }
                let drives = DriveScanner.scan(bench: StoragePool.load().bench)
                guard let target = StoragePool.match(drive, in: drives) else {
                    throw VMacError(.notFound, "no drive '\(drive)'", hint: "see `vmac storage list`")
                }
                if case .vmDisks = target.eligibility(overrides: cfg.overrides) {} else {
                    throw VMacError(.storage, "\(target.name) can't hold VM disks (\(target.fileSystem), \(target.isReadOnly ? "read-only" : "needs APFS"))")
                }
                guard let home = DriveScanner.drive(containing: b.root, in: drives) else { throw VMacError(.storage, "can't tell which drive the VM folder is on") }

                let all = DiskMove.named(cfg)
                let chosen = disk == "all" ? all : all.filter { $0.0 == disk }
                guard !chosen.isEmpty else { throw VMacError(.usage, "no disk '\(disk)'", hint: "one of: \(all.map(\.0).joined(separator: ", ")), all") }

                var moved: [String] = []
                for (name, spec) in chosen {
                    let src = try b.resolve(spec, drives: drives)
                    guard let from = DriveScanner.drive(containing: src, in: drives) else { throw VMacError(.storage, "can't find the drive holding \(src.path)") }
                    if from.volumeUUID == target.volumeUUID {
                        Output.err("\(name) is already on \(target.name)")
                        continue
                    }
                    let mover = DiskMove(bundle: b, cfg: cfg, verify: !noVerify, quiet: globals.json)
                    let newSpec = try mover.move(name: name, spec: spec, from: src, fromDrive: from, to: target, home: home, force: force)
                    // Save after each disk, so a failure on the next one leaves the config matching the files.
                    if name == "boot" { cfg.storage.boot = newSpec } else if let i = Int(name.dropFirst("data-".count)) { cfg.storage.data[i - 1] = newSpec }
                    try cfg.save(to: b.root)
                    if !keepOld { mover.removeOld(src) } else { Output.err("kept the old image at \(Paths.tildify(src.path))") }
                    moved.append(name)
                    if !globals.json { print("moved \(name) to \(target.name)") }
                }
                if globals.json { Output.json(["moved": moved, "drive": [target.name]]) }
            }
        }
    }
}

@MainActor
struct DiskMove {
    let bundle: VMBundle
    let cfg: VMConfig
    let verify: Bool
    let quiet: Bool

    nonisolated static func named(_ c: VMConfig) -> [(String, DiskSpec)] {
        [("boot", c.storage.boot)] + c.storage.data.enumerated().map { ("data-\($0.offset + 1)", $0.element) }
    }

    func note(_ s: String) { if !quiet { Output.err(s) } }

    /// Snapshot images of `disk` (they sit in snapshots/<name>/ next to it), keyed by snapshot name.
    func snapshotImages(of disk: URL) -> [(String, URL)] {
        Snapshots(bundle).list().compactMap { n in
            let u = disk.deletingLastPathComponent().appendingPathComponent("snapshots/\(n)/\(disk.lastPathComponent)")
            return FileManager.default.fileExists(atPath: u.path) ? (n, u) : nil
        }
    }

    func progress(_ label: String) -> (ProgressPrinter, (UInt64, UInt64) -> Void) {
        let p = ProgressPrinter(label: label)
        return (p, { done, total in if !quiet && total > 0 { MainActor.assumeIsolated { p.update(Double(done) / Double(total)) } } })
    }

    /// Copies one disk (and its snapshots) to `target`. Returns the updated spec. Old files are left in place.
    func move(name: String, spec: DiskSpec, from src: URL, fromDrive: Drive, to target: Drive, home: Drive, force: Bool) throws -> DiskSpec {
        var newSpec = spec
        newSpec.place(on: target, home: home, vmUUID: cfg.uuid, fileName: src.lastPathComponent)
        let dst = try bundle.resolve(newSpec, drives: [target, home])
        let snaps = snapshotImages(of: src)

        let used = DiskMover.allocated(src)
        let room = force ? target.available : target.usable
        guard room.bytes > used.bytes else {
            throw VMacError(.capExceeded, "\(name) uses \(used) but \(target.name) has \(room) \(force ? "free" : "usable (free minus the \(target.reserve) reserve)")",
                            hint: force ? "free some space on \(target.name)" : "free some space, or pass --force to dip into the reserve")
        }
        note("moving \(name) (\(used) used of \(spec.size)) from \(fromDrive.name) to \(target.name)" +
             (snaps.isEmpty ? "" : ", with snapshot\(snaps.count == 1 ? "" : "s") \(snaps.map(\.0).joined(separator: ", "))"))

        try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: dst.path) {
            throw VMacError(.storage, "\(dst.path) already exists", hint: "a previous move may have been interrupted; remove it if it isn't in use")
        }
        var made: [URL] = []
        do {
            let tmp = dst.appendingPathExtension("moving")
            try? FileManager.default.removeItem(at: tmp)
            made.append(tmp)
            var (bar, cb) = progress("copy   ")
            try DiskMover.sparseCopy(from: src, to: tmp, progress: cb)
            bar.finish()
            if verify {
                (bar, cb) = progress("verify ")
                guard try DiskMover.verify(src, equals: tmp, progress: cb) else { throw VMacError(.io, "the copy of \(name) doesn't match the original") }
                bar.finish()
            }
            try FileManager.default.moveItem(at: tmp, to: dst)
            made.append(dst)
            for (snapName, snap) in snaps {
                let out = dst.deletingLastPathComponent().appendingPathComponent("snapshots/\(snapName)/\(dst.lastPathComponent)")
                try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
                made.append(out)
                (bar, cb) = progress("snapshot \(snapName)")
                let changed = try DiskMover.clonePatch(snapshot: snap, snapshotBase: src, base: dst, to: out, progress: cb)
                bar.finish()
                if verify {
                    (bar, cb) = progress("verify \(snapName)")
                    guard try DiskMover.verify(snap, equals: out, progress: cb) else { throw VMacError(.io, "the copy of snapshot \(snapName) doesn't match") }
                    bar.finish()
                }
                note("  snapshot \(snapName): \(changed) differs from the disk")
            }
            if newSpec.volumeUUID != nil {
                try? JSONFile.write(["vm": bundle.root.path, "name": cfg.name], to: dst.deletingLastPathComponent().appendingPathComponent("owner.json"))
            }
            _ = try? Shell.run("/usr/bin/tmutil", ["addexclusion", dst.path])
        } catch {
            for u in made.reversed() { try? FileManager.default.removeItem(at: u) }
            throw error
        }
        return newSpec
    }

    /// Deletes the old image, its snapshots, and the folder vmac made for them if nothing else is left.
    func removeOld(_ src: URL) {
        let fm = FileManager.default
        for (_, s) in snapshotImages(of: src) {
            try? fm.removeItem(at: s)
            let dir = s.deletingLastPathComponent()
            if (try? fm.contentsOfDirectory(atPath: dir.path))?.isEmpty == true { try? fm.removeItem(at: dir) }
        }
        try? fm.removeItem(at: src)
        let dir = src.deletingLastPathComponent()
        let snapsDir = dir.appendingPathComponent("snapshots")
        if (try? fm.contentsOfDirectory(atPath: snapsDir.path))?.isEmpty == true { try? fm.removeItem(at: snapsDir) }
        // An external storage folder (<drive>/.vmac-storage.noindex/<uuid>/) that only has owner.json left.
        if dir.lastPathComponent == cfg.uuid.uuidString,
           let left = try? fm.contentsOfDirectory(atPath: dir.path), left.allSatisfy({ $0 == "owner.json" || $0 == ".DS_Store" }) {
            try? fm.removeItem(at: dir)
        }
    }
}
