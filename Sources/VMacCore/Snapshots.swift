import Foundation
import Darwin

/// Snapshots of a stopped VM: APFS clones (instant, share blocks until either side changes).
/// Each disk is cloned next to itself (clones must stay on one volume); aux storage is cloned in the VM folder.
public struct Snapshots: Sendable {
    public let bundle: VMBundle

    public init(_ bundle: VMBundle) { self.bundle = bundle }

    struct Item { var source: URL; var snapshot: URL }

    func items(_ name: String, cfg: VMConfig, drives: [Drive]) throws -> [Item] {
        var out = [Item(source: bundle.auxURL, snapshot: bundle.snapshotsDir.appendingPathComponent(name).appendingPathComponent("aux.img"))]
        for disk in [cfg.storage.boot] + cfg.storage.data {
            let src = try bundle.resolve(disk, drives: drives)
            let dir = src.deletingLastPathComponent().appendingPathComponent("snapshots").appendingPathComponent(name)
            out.append(Item(source: src, snapshot: dir.appendingPathComponent(src.lastPathComponent)))
        }
        return out
    }

    public func list() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: bundle.snapshotsDir.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    public func create(_ name: String, cfg: VMConfig, drives: [Drive]) throws {
        try Self.validate(name)
        guard bundle.runningPID == nil else { throw VMacError(.wrongState, "stop the VM before taking a snapshot") }
        guard !list().contains(name) else { throw VMacError(.usage, "snapshot '\(name)' already exists") }
        let items = try items(name, cfg: cfg, drives: drives)
        var done: [URL] = []
        do {
            for i in items {
                try FileManager.default.createDirectory(at: i.snapshot.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Self.clone(i.source, to: i.snapshot)
                done.append(i.snapshot)
            }
            // Pending guest steps belong to the disks' state (e.g. a fresh clone still needs its host name).
            let tasks = GuestTasks.url(bundle)
            if FileManager.default.fileExists(atPath: tasks.path) {
                try FileManager.default.copyItem(at: tasks, to: bundle.snapshotsDir.appendingPathComponent(name).appendingPathComponent(tasks.lastPathComponent))
            }
        } catch {
            done.forEach { try? FileManager.default.removeItem(at: $0) }
            throw error
        }
    }

    /// Puts the VM's disks back to the snapshot. Data disks added after the snapshot was taken are emptied and
    /// formatted again at the next boot, since the restored system can't unlock them (the returned notes say so);
    /// disk sizes in vmac.json follow the restored images.
    @discardableResult
    public func restore(_ name: String, cfg: VMConfig, drives: [Drive]) throws -> [String] {
        guard bundle.runningPID == nil else { throw VMacError(.wrongState, "stop the VM before restoring a snapshot") }
        guard list().contains(name) else { throw VMacError(.notFound, "no snapshot named '\(name)'") }
        let all = try items(name, cfg: cfg, drives: drives)
        var notes: [String] = []
        var use: [Item] = []
        var fresh: [URL] = []
        for (n, i) in all.enumerated() {
            if FileManager.default.fileExists(atPath: i.snapshot.path) { use.append(i); continue }
            // items: aux, boot, then data disks
            guard n >= 2 else { throw VMacError(.storage, "snapshot '\(name)' is incomplete: \(i.snapshot.path) is missing") }
            fresh.append(i.source)
            notes.append("data-\(n - 1) was added after '\(name)', so the restored system can't unlock it; it was emptied and is formatted again at the next start")
        }
        bundle.discardState() // a saved state no longer matches the disks
        for i in use {
            let tmp = i.source.appendingPathExtension("restoring")
            try? FileManager.default.removeItem(at: tmp)
            try Self.clone(i.snapshot, to: tmp)
            _ = try FileManager.default.replaceItemAt(i.source, withItemAt: tmp)
        }
        let fm = FileManager.default
        let tasks = GuestTasks.url(bundle), saved = bundle.snapshotsDir.appendingPathComponent(name).appendingPathComponent(tasks.lastPathComponent)
        try? fm.removeItem(at: tasks)
        if fm.fileExists(atPath: saved.path) { try? fm.copyItem(at: saved, to: tasks) }
        // Data disks newer than the snapshot: macOS ties an internal volume's encryption key to the system that
        // formatted it, so the restored (older) system can't read them. Empty them; the guest formats them again.
        for u in fresh {
            let size = (try? fm.attributesOfItem(atPath: u.path)[.size] as? NSNumber)?.uint64Value ?? 0
            try? fm.removeItem(at: u)
            try MachineBuilder.createSparseDisk(at: u, size: ByteSize(bytes: size))
        }
        if !fresh.isEmpty { try? GuestTasks.add(GuestTasks(disks: true), to: bundle) }

        // A disk grown after the snapshot comes back at its old size.
        if var c = try? bundle.loadConfig() {
            let before = c
            func size(_ d: DiskSpec) -> ByteSize? {
                (try? bundle.resolve(d, drives: drives)).flatMap { try? fm.attributesOfItem(atPath: $0.path)[.size] as? NSNumber }.map { ByteSize(bytes: $0.uint64Value) }
            }
            if let s = size(c.storage.boot) { c.storage.boot.size = s }
            for i in c.storage.data.indices { if let s = size(c.storage.data[i]) { c.storage.data[i].size = s } }
            if c != before {
                try? c.save(to: bundle.root)
                notes.append("disk sizes are back to what they were in '\(name)'")
            }
        }
        return notes
    }

    public func delete(_ name: String, cfg: VMConfig, drives: [Drive]) throws {
        guard list().contains(name) else { throw VMacError(.notFound, "no snapshot named '\(name)'") }
        for i in try items(name, cfg: cfg, drives: drives) {
            try? FileManager.default.removeItem(at: i.snapshot.deletingLastPathComponent())
        }
        try? FileManager.default.removeItem(at: bundle.snapshotsDir.appendingPathComponent(name))
    }

    /// Data disks ("data-N") that the snapshot doesn't include; restoring it empties them.
    public func newerDisks(than name: String, cfg: VMConfig, drives: [Drive]) -> [String] {
        guard let all = try? items(name, cfg: cfg, drives: drives) else { return [] }
        return all.enumerated().compactMap { n, i in n >= 2 && !FileManager.default.fileExists(atPath: i.snapshot.path) ? "data-\(n - 1)" : nil }
    }

    static func validate(_ name: String) throws {
        let ok = !name.isEmpty && name.count <= 64 && name.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) } && !name.hasPrefix(".")
        guard ok else { throw VMacError(.usage, "snapshot names use letters, digits, - _ . (max 64)") }
    }

    public static func clone(_ src: URL, to dst: URL) throws {
        guard clonefile(src.path, dst.path, 0) == 0 else {
            let msg = String(cString: strerror(errno))
            throw VMacError(.storage, "clone \(src.lastPathComponent) failed: \(msg)",
                            hint: errno == ENOTSUP ? "snapshots need APFS" : nil)
        }
    }
}
