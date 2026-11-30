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
        } catch {
            done.forEach { try? FileManager.default.removeItem(at: $0) }
            throw error
        }
    }

    public func restore(_ name: String, cfg: VMConfig, drives: [Drive]) throws {
        guard bundle.runningPID == nil else { throw VMacError(.wrongState, "stop the VM before restoring a snapshot") }
        guard list().contains(name) else { throw VMacError(.notFound, "no snapshot named '\(name)'") }
        for i in try items(name, cfg: cfg, drives: drives) {
            guard FileManager.default.fileExists(atPath: i.snapshot.path) else {
                throw VMacError(.storage, "snapshot '\(name)' is incomplete: \(i.snapshot.path) is missing")
            }
        }
        try? FileManager.default.removeItem(at: bundle.stateURL) // a saved state no longer matches the disks
        for i in try items(name, cfg: cfg, drives: drives) {
            let tmp = i.source.appendingPathExtension("restoring")
            try? FileManager.default.removeItem(at: tmp)
            try Self.clone(i.snapshot, to: tmp)
            _ = try FileManager.default.replaceItemAt(i.source, withItemAt: tmp)
        }
    }

    public func delete(_ name: String, cfg: VMConfig, drives: [Drive]) throws {
        guard list().contains(name) else { throw VMacError(.notFound, "no snapshot named '\(name)'") }
        for i in try items(name, cfg: cfg, drives: drives) {
            try? FileManager.default.removeItem(at: i.snapshot.deletingLastPathComponent())
        }
        try? FileManager.default.removeItem(at: bundle.snapshotsDir.appendingPathComponent(name))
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
