import Foundation
import DiskArbitration
import IOKit

// Storage pool (PLAN.md §4): find drives, rank them by speed, cap disks to real free space.

public enum MediumKind: String, Codable, Sendable { case ssd, hdd, unknown }

public struct Drive: Sendable, Equatable {
    public var name: String
    public var mountPath: String
    public var volumeUUID: String
    public var isInternal: Bool
    public var isRemovable: Bool
    public var isReadOnly: Bool
    public var isLocal: Bool
    public var fileSystem: String          // "apfs", "exfat", "hfs", ...
    public var busProtocol: String         // "Apple Fabric", "USB", "Thunderbolt", "PCI-Express", ...
    public var medium: MediumKind
    public var mediaName: String?
    public var total: ByteSize
    public var available: ByteSize
    public var ownersEnabled: Bool
    public var bench: BenchResult?

    public var isAPFS: Bool { fileSystem == "apfs" }

    /// Space vmac keeps free on every drive: the larger of 10G or 5% of the drive.
    public var reserve: ByteSize { max(.gib(10), ByteSize(bytes: total.bytes / 20)) }
    /// What a new disk image may be capped at on this drive.
    public var usable: ByteSize { available - reserve }

    public var kindLabel: String {
        let where_ = isInternal ? "internal" : "external"
        let med = medium == .unknown ? (bench.map { $0.looksLikeFlash ? "flash" : "disk" } ?? "drive") : medium.rawValue
        return "\(where_) \(busProtocol) \(med)"
    }

    /// Higher is faster. Benchmarks win over guesses from bus type.
    public var score: Int {
        if let b = bench { return b.score }
        switch (isInternal, medium) {
        case (true, .ssd), (true, .unknown): return 1000
        case (_, .hdd): return 100
        default: break
        }
        let p = busProtocol.lowercased()
        if p.contains("thunderbolt") || p.contains("pci") { return 800 }
        if p.contains("usb") { return medium == .ssd ? 500 : 400 }
        return 300
    }

    public enum Eligibility: Equatable, Sendable {
        case vmDisks            // can hold VM disk images (and anything else)
        case cacheOnly(String)  // can hold the installer cache only; reason
        case excluded(String)   // reason
    }

    public func eligibility(overrides: Overrides = .init()) -> Eligibility {
        if !isLocal { return .excluded("network volume") }
        if isReadOnly { return .excluded("read-only") }
        if !isAPFS && !overrides.nonApfsDisks {
            return .cacheOnly("\(fileSystem) has no sparse files or clones; format as APFS to hold VM disks")
        }
        return .vmDisks
    }
}

public struct BenchResult: Codable, Sendable, Equatable {
    public var seqWriteMBps: Double
    public var seqReadMBps: Double
    public var randomReadIOPS: Double
    public var measuredAt: Date

    public init(seqWriteMBps: Double, seqReadMBps: Double, randomReadIOPS: Double, measuredAt: Date) {
        self.seqWriteMBps = seqWriteMBps; self.seqReadMBps = seqReadMBps
        self.randomReadIOPS = randomReadIOPS; self.measuredAt = measuredAt
    }

    public var looksLikeFlash: Bool { randomReadIOPS > 800 }
    /// Weighted toward random I/O, which dominates VM responsiveness.
    public var score: Int { Int(randomReadIOPS / 10 + seqReadMBps / 4 + seqWriteMBps / 2) }
}

public enum DriveScanner {
    /// Every mounted, user-visible volume (the boot volume appears as "/").
    public static func scan(bench: [String: BenchResult] = [:]) -> [Drive] {
        let keys: [URLResourceKey] = [
            .volumeNameKey, .volumeUUIDStringKey, .volumeIsInternalKey, .volumeIsRemovableKey,
            .volumeIsReadOnlyKey, .volumeIsLocalKey, .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
        ]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        var drives: [Drive] = []
        for url in urls {
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            let path = url.path
            if path.hasPrefix("/System/Volumes") { continue }
            var fs = statfs()
            guard statfs(path, &fs) == 0 else { continue }
            let fsType = withUnsafeBytes(of: fs.f_fstypename) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            if ["devfs", "autofs", "nullfs"].contains(fsType) { continue }
            let owners = (fs.f_flags & UInt32(MNT_IGNORE_OWNERSHIP)) == 0
            let uuid = v.volumeUUIDString ?? "path:\(path)"
            let available = UInt64(v.volumeAvailableCapacityForImportantUsage ?? Int64(v.volumeAvailableCapacity ?? 0))
            let da = diskArbitrationInfo(path: path)
            drives.append(Drive(
                name: path == "/" ? (v.volumeName ?? "Macintosh HD") : (v.volumeName ?? url.lastPathComponent),
                mountPath: path,
                volumeUUID: uuid,
                isInternal: da.isInternal ?? v.volumeIsInternal ?? false,
                isRemovable: v.volumeIsRemovable ?? false,
                isReadOnly: path == "/" ? false : (v.volumeIsReadOnly ?? false), // "/" is the sealed system; writes land on Data
                isLocal: v.volumeIsLocal ?? true,
                fileSystem: fsType,
                busProtocol: da.protocol ?? "unknown",
                medium: da.medium,
                mediaName: da.mediaName,
                total: ByteSize(bytes: UInt64(v.volumeTotalCapacity ?? 0)),
                available: ByteSize(bytes: available),
                ownersEnabled: owners,
                bench: bench[uuid]
            ))
        }
        return drives
    }

    /// The drive that contains `url` (longest matching mount path).
    public static func drive(containing url: URL, in drives: [Drive]) -> Drive? {
        let p = url.resolvingSymlinksInPath().standardizedFileURL.path
        return drives
            .filter { $0.mountPath == "/" || p == $0.mountPath || p.hasPrefix($0.mountPath + "/") }
            .max { $0.mountPath.count < $1.mountPath.count }
    }

    struct DAInfo { var isInternal: Bool?; var `protocol`: String?; var medium: MediumKind = .unknown; var mediaName: String? }

    static func diskArbitrationInfo(path: String) -> DAInfo {
        var info = DAInfo()
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, URL(fileURLWithPath: path) as CFURL),
              let desc = DADiskCopyDescription(disk) as? [CFString: Any] else { return info }
        info.isInternal = desc[kDADiskDescriptionDeviceInternalKey] as? Bool
        info.protocol = desc[kDADiskDescriptionDeviceProtocolKey] as? String
        info.mediaName = (desc[kDADiskDescriptionDeviceModelKey] as? String)?.trimmingCharacters(in: .whitespaces)
        // Medium type lives on an IOKit ancestor of the whole physical disk ("Device Characteristics").
        if let whole = DADiskCopyWholeDisk(disk) {
            var service = DADiskCopyIOMedia(whole)
            // APFS volumes sit on a synthesized container disk; walk up until a physical device answers.
            var hops = 0
            while service != IO_OBJECT_NULL, hops < 24 {
                if let chars = IORegistryEntryCreateCFProperty(service, "Device Characteristics" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [String: Any],
                   let medium = chars["Medium Type"] as? String {
                    info.medium = medium.lowercased().contains("solid") ? .ssd : (medium.lowercased().contains("rotational") ? .hdd : .unknown)
                    break
                }
                var parent: io_registry_entry_t = IO_OBJECT_NULL
                let kr = IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent)
                IOObjectRelease(service)
                service = kr == KERN_SUCCESS ? parent : IO_OBJECT_NULL
                hops += 1
            }
            if service != IO_OBJECT_NULL { IOObjectRelease(service) }
        }
        return info
    }
}

/// ~/.vmac/storage.json: which drives vmac may use, and benchmark results.
public struct StoragePool: Codable, Sendable {
    public struct Member: Codable, Sendable, Equatable {
        public var volumeUUID: String
        public var name: String
        public var addedAt: Date
        public init(volumeUUID: String, name: String, addedAt: Date) {
            self.volumeUUID = volumeUUID; self.name = name; self.addedAt = addedAt
        }
    }

    /// Empty means "auto": every eligible local drive.
    public var members: [Member] = []
    public var defaultVolumeUUID: String?
    public var bench: [String: BenchResult] = [:]

    public init() {}

    public static var url: URL { Paths.vmacHome.appendingPathComponent("storage.json") }

    public static func load() -> StoragePool {
        (try? JSONFile.read(StoragePool.self, from: url)) ?? StoragePool()
    }

    public func save() throws {
        try Paths.ensureVmacHome()
        try JSONFile.write(self, to: Self.url)
    }

    public var isAuto: Bool { members.isEmpty }

    public func contains(_ d: Drive) -> Bool { isAuto || members.contains { $0.volumeUUID == d.volumeUUID } }

    /// Drives selected for a VM, best first. `selectors` (names or UUIDs) narrows the pool for one VM.
    public func candidates(from drives: [Drive], selectors: [String]? = nil, overrides: Overrides = .init()) throws -> [Drive] {
        var list = drives.filter { contains($0) }
        if let sel = selectors, !sel.isEmpty {
            list = try sel.map { s in
                guard let d = Self.match(s, in: drives) else {
                    throw VMacError(.storage, "no mounted drive matches '\(s)'", hint: "see `vmac storage list`")
                }
                return d
            }
        }
        return list.sorted { a, b in
            if a.volumeUUID == defaultVolumeUUID, a.score == b.score { return true }
            return a.score > b.score
        }
    }

    public static func match(_ selector: String, in drives: [Drive]) -> Drive? {
        let s = selector.lowercased()
        if s == "internal" || s == "/" { return drives.first { $0.mountPath == "/" } }
        return drives.first { $0.volumeUUID.lowercased() == s }
            ?? drives.first { $0.name.lowercased() == s }
            ?? drives.first { $0.mountPath.lowercased() == s }
    }
}

/// Where each piece of a new VM goes (PLAN.md §4, D11).
public struct Placement: Sendable, CustomStringConvertible {
    public struct Item: Sendable {
        public var role: String          // "boot", "data", "ipsw"
        public var drive: Drive
        public var size: ByteSize
        public var label: String?
    }
    public var boot: Item
    public var data: [Item]
    public var ipsw: Item?
    public var warnings: [String]

    public var description: String {
        var lines = ["  boot  \(boot.size)  on \(boot.drive.name) (\(boot.drive.kindLabel))"]
        for d in data { lines.append("  data  \(d.size)  on \(d.drive.name) (\(d.drive.kindLabel))\(d.label.map { " \"\($0)\"" } ?? "")") }
        if let i = ipsw { lines.append("  ipsw  \(i.size)  on \(i.drive.name) (\(i.drive.kindLabel))") }
        return lines.joined(separator: "\n")
    }
}

public enum Placer {
    /// Smallest boot disk vmac will create; macOS 27 needs roughly this much after install.
    public static let minBootSize = ByteSize.gib(40)

    /// - Parameters:
    ///   - requested: total disk requested (boot + overflow).
    ///   - explicitData: data disks the user pinned to drives.
    ///   - ipswNeeded: bytes to download (nil if already cached).
    ///   - candidates: selected drives, best first.
    ///   - allDrives: every mounted drive (the installer cache may use cache-only drives).
    public static func plan(requested: ByteSize, explicitData: [DiskSpec], ipswNeeded: ByteSize?,
                            candidates: [Drive], allDrives: [Drive], overrides: Overrides) throws -> Placement {
        var warnings: [String] = []
        var remaining: [String: ByteSize] = [:]
        for d in allDrives { remaining[d.volumeUUID] = d.usable }

        // The installer goes on the slowest drive with room: it is read once.
        var ipswItem: Placement.Item?
        if let need = ipswNeeded {
            let pool = allDrives.filter { d in
                guard candidates.contains(where: { $0.volumeUUID == d.volumeUUID }) else { return false }
                if case .excluded = d.eligibility(overrides: overrides) { return false }
                return true
            }
            guard let d = pool.sorted(by: { $0.score < $1.score }).first(where: { (remaining[$0.volumeUUID] ?? .init(bytes: 0)) >= need }) else {
                throw VMacError(.storage, "no selected drive has \(need) free (plus reserve) for the macOS installer",
                                hint: Self.spaceHint(candidates))
            }
            remaining[d.volumeUUID] = remaining[d.volumeUUID]! - need
            ipswItem = .init(role: "ipsw", drive: d, size: need, label: nil)
        }

        let diskDrives = candidates.filter { $0.eligibility(overrides: overrides) == .vmDisks }
        guard !diskDrives.isEmpty else {
            throw VMacError(.storage, "none of the selected drives can hold VM disks (they must be local, writable APFS)",
                            hint: "see `vmac storage list`")
        }

        // Explicit data disks first, so the boot disk sees what is left.
        var data: [Placement.Item] = []
        for spec in explicitData {
            let d: Drive
            if spec.drive == "auto" {
                guard let best = diskDrives.first(where: { (remaining[$0.volumeUUID] ?? .init(bytes: 0)) >= spec.size }) else {
                    throw VMacError(.storage, "no selected drive has room for a \(spec.size) data disk", hint: Self.spaceHint(diskDrives))
                }
                d = best
            } else {
                guard let m = StoragePool.match(spec.drive, in: diskDrives) else {
                    throw VMacError(.storage, "data disk drive '\(spec.drive)' is not a selected APFS drive")
                }
                d = m
            }
            try take(spec.size, on: d, remaining: &remaining, overrides: overrides, warnings: &warnings, what: "data disk")
            data.append(.init(role: "data", drive: d, size: spec.size, label: spec.label))
        }

        // Boot disk: fastest drive that fits the whole request; otherwise fastest that fits the minimum,
        // and the rest overflows onto the next drives as data disks.
        let free = { (d: Drive) in remaining[d.volumeUUID] ?? .init(bytes: 0) }
        if let d = diskDrives.first(where: { free($0) >= requested }) {
            if d.volumeUUID != diskDrives[0].volumeUUID {
                warnings.append("boot disk goes on \(d.name), not the faster \(diskDrives[0].name), which has only \(free(diskDrives[0])) usable")
            }
            remaining[d.volumeUUID] = free(d) - requested
            return Placement(boot: .init(role: "boot", drive: d, size: requested, label: nil), data: data, ipsw: ipswItem, warnings: warnings)
        }

        guard let bootDrive = diskDrives.first(where: { free($0) >= minBootSize }) else {
            if overrides.disk, let d = diskDrives.first {
                warnings.append("disk override: \(requested) boot disk on \(d.name) exceeds its \(free(d)) usable space; StorageGuard will pause the VM if the drive fills")
                return Placement(boot: .init(role: "boot", drive: d, size: requested, label: nil), data: data, ipsw: ipswItem, warnings: warnings)
            }
            throw VMacError(.capExceeded, "no selected drive has \(minBootSize) usable for the boot disk",
                            hint: Self.spaceHint(diskDrives) + "; or add --override disk")
        }
        let bootSize = free(bootDrive)
        remaining[bootDrive.volumeUUID] = .init(bytes: 0)
        var left = requested - bootSize
        var n = data.count
        for d in diskDrives where d.volumeUUID != bootDrive.volumeUUID && left.bytes > 0 {
            let chunk = min(left, free(d))
            guard chunk >= .gib(1) else { continue }
            n += 1
            data.append(.init(role: "data", drive: d, size: chunk, label: n == 1 ? "VMac Data" : "VMac Data \(n)"))
            remaining[d.volumeUUID] = free(d) - chunk
            left = left - chunk
        }
        if left.bytes > 0 {
            if overrides.disk {
                data[data.count - 1].size = data[data.count - 1].size + left
                warnings.append("disk override: \(left) more than the selected drives can hold; StorageGuard will pause the VM if a drive fills")
            } else {
                let total = bootSize + data.reduce(ByteSize(bytes: 0)) { $0 + $1.size }
                throw VMacError(.capExceeded, "requested \(requested) but the selected drives can hold at most \(total) after reserves",
                                hint: "ask for less, add drives with `vmac storage add`, or add --override disk")
            }
        }
        warnings.append("\(requested) didn't fit on \(bootDrive.name): boot disk is \(bootSize), the rest is \(data.count) data disk(s) on slower drives")
        return Placement(boot: .init(role: "boot", drive: bootDrive, size: bootSize, label: nil), data: data, ipsw: ipswItem, warnings: warnings)
    }

    static func take(_ size: ByteSize, on d: Drive, remaining: inout [String: ByteSize], overrides: Overrides,
                     warnings: inout [String], what: String) throws {
        let free = remaining[d.volumeUUID] ?? .init(bytes: 0)
        if size > free {
            guard overrides.disk else {
                throw VMacError(.capExceeded, "\(what) of \(size) exceeds the \(free) usable on \(d.name) (free space minus \(d.reserve) reserve)",
                                hint: "use a smaller size or add --override disk")
            }
            warnings.append("disk override: \(what) \(size) on \(d.name) exceeds its \(free) usable space")
        }
        remaining[d.volumeUUID] = free - size
    }

    public static func spaceHint(_ drives: [Drive]) -> String {
        let s = drives.map { "\($0.name): \($0.usable) usable" }.joined(separator: ", ")
        return "\(s.isEmpty ? "no drives selected" : s); free space or connect a drive and run `vmac storage add`"
    }
}
