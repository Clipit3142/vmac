import Foundation

/// Free space on a drive that holds one of the running VM's disks.
public struct DriveHealth: Codable, Sendable, Equatable {
    public enum Level: String, Codable, Sendable { case ok, low, critical, missing }
    public var drive: String
    public var free: String
    public var freeBytes: UInt64
    public var level: Level
}

/// Decides when a running VM must be paused to protect its disks (PLAN.md §4).
///
/// Sparse disk images take host space as the guest writes. If the host drive fills, guest writes fail and
/// the guest file system can be corrupted, so the VM is paused before that point and resumed automatically
/// once space is back. A drive that disappears (unplugged) also pauses the VM.
public struct StorageGuard: Sendable {
    /// Below this the VM is paused.
    public static let critical = ByteSize.gib(2)
    /// A guard-initiated pause is lifted once free space is back above this.
    public static let resumeAbove = ByteSize.gib(4)

    public struct Disk: Sendable { public var drive: String; public var imageURL: URL; public var reserve: ByteSize }
    public var disks: [Disk]

    public init(disks: [Disk]) { self.disks = disks }

    public init(bundle: VMBundle, config: VMConfig, drives: [Drive]) {
        var list: [Disk] = []
        for spec in [config.storage.boot] + config.storage.data {
            guard let url = try? bundle.resolve(spec, drives: drives) else { continue }
            let d = DriveScanner.drive(containing: url, in: drives)
            list.append(Disk(drive: d?.name ?? spec.drive, imageURL: url, reserve: d?.reserve ?? .gib(10)))
        }
        disks = list
    }

    /// One entry per drive (several disks on one drive are reported once).
    public func check(freeSpace: (URL) -> UInt64? = StorageGuard.freeSpace) -> [DriveHealth] {
        var seen = Set<String>()
        var out: [DriveHealth] = []
        for d in disks where !seen.contains(d.drive) {
            seen.insert(d.drive)
            guard FileManager.default.fileExists(atPath: d.imageURL.path), let free = freeSpace(d.imageURL) else {
                out.append(DriveHealth(drive: d.drive, free: "-", freeBytes: 0, level: .missing))
                continue
            }
            let level: DriveHealth.Level = free < Self.critical.bytes ? .critical : (free < d.reserve.bytes ? .low : .ok)
            out.append(DriveHealth(drive: d.drive, free: ByteSize(bytes: free).description, freeBytes: free, level: level))
        }
        return out
    }

    /// Free space on the volume holding `url`. The "important usage" figure (which counts purgeable space)
    /// can fail or stall on slow USB drives; statfs is the plain fallback, so a slow answer never reads as an
    /// unplugged drive.
    public static func freeSpace(_ url: URL) -> UInt64? {
        let dir = url.deletingLastPathComponent()
        if let v = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let n = v.volumeAvailableCapacityForImportantUsage, n > 0 { return UInt64(n) }
        var st = statfs()
        guard statfs(dir.path, &st) == 0 else { return nil }
        return UInt64(st.f_bavail) * UInt64(st.f_bsize)
    }

    /// Should a running VM be paused, given this health report? Returns the reason.
    public static func pauseReason(_ health: [DriveHealth]) -> String? {
        if let m = health.first(where: { $0.level == .missing }) { return "storage: drive \(m.drive) is disconnected" }
        if let c = health.first(where: { $0.level == .critical }) { return "storage: \(c.drive) has only \(c.free) free" }
        return nil
    }

    /// May a guard-initiated pause be lifted?
    public static func canResume(_ health: [DriveHealth]) -> Bool {
        health.allSatisfy { $0.level != .missing && $0.freeBytes >= resumeAbove.bytes }
    }
}
