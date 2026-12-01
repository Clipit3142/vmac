import ArgumentParser
import Foundation
import VMacCore

// `vmac disk …`: where a VM's disks live, and moving them to another drive (PLAN.md §12b S1).

struct DiskCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "disk",
        abstract: "Show a VM's disks or move them to another drive.",
        subcommands: [ListDisks.self, Move.self], defaultSubcommand: ListDisks.self)

    struct DiskRow: Encodable {
        var disk: String, size: String, used: String, drive: String, kind: String, path: String
    }

    struct ListDisks: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "List the VM's disks: size, space used and drive.")
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let b = try globals.bundle()
                let c = try b.loadConfig()
                let drives = DriveScanner.scan()
                let rows = DiskMove.named(c).map { name, spec -> DiskRow in
                    let url = try? b.resolve(spec, drives: drives)
                    let d = url.flatMap { DriveScanner.drive(containing: $0, in: drives) }
                    return DiskRow(disk: name, size: "\(spec.size)", used: url.map { "\(DiskMover.allocated($0))" } ?? "-",
                                   drive: d?.name ?? "\(spec.drive) (not connected)", kind: d?.kindLabel ?? "-",
                                   path: url.map { Paths.tildify($0.path) } ?? "-")
                }
                if globals.json { Output.json(rows); return }
                Output.table(rows.map { [$0.disk, $0.size, $0.used, $0.drive, $0.kind, $0.path] },
                             header: ["DISK", "SIZE", "USED", "DRIVE", "KIND", "PATH"])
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
