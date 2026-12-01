import Foundation
import Testing
@testable import VMacCore

/// Growing disk images (PLAN.md §4): partition table rewrite and recovery-container move, on small fake images
/// laid out like a macOS guest's boot disk.
@Suite struct DiskGrowTests {
    static let iboot = UUID(uuidString: "69646961-6700-11AA-AA11-00306543ECAC")!

    /// A sparse image with a protective MBR, a GPT and the given partitions; each partition's first and last
    /// sectors hold a recognizable pattern.
    static func makeImage(sectors n: UInt64, parts: [(UUID, UInt64, UInt64, String)]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vmac-grow-\(UUID()).img")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let fd = open(url.path, O_RDWR)
        defer { close(fd) }
        ftruncate(fd, off_t(n * 512))
        var entries = [UInt8](repeating: 0, count: 128 * 128)
        for (i, p) in parts.enumerated() {
            let o = i * 128
            entries.replaceSubrange(o..<o + 16, with: GPT.guidBytes(p.0))
            entries.replaceSubrange(o + 16..<o + 32, with: GPT.guidBytes(UUID()))
            GPT.put64(&entries, o + 32, p.1)
            GPT.put64(&entries, o + 40, p.2)
            for (k, u) in p.3.utf16.enumerated() { entries[o + 56 + 2 * k] = UInt8(u & 0xFF); entries[o + 57 + 2 * k] = UInt8(u >> 8) }
            try GPT.pwriteAll(fd, pattern(i, first: true), at: p.1 * 512)
            try GPT.pwriteAll(fd, pattern(i, first: false), at: p.2 * 512)
        }
        var h = [UInt8](repeating: 0, count: 92)
        h.replaceSubrange(0..<8, with: Array("EFI PART".utf8))
        GPT.put32(&h, 8, 0x0001_0000)
        GPT.put32(&h, 12, 92)
        GPT.put64(&h, 24, 1)
        GPT.put64(&h, 32, n - 1)
        GPT.put64(&h, 40, 34)
        GPT.put64(&h, 48, n - 34)
        h.replaceSubrange(56..<72, with: GPT.guidBytes(UUID()))
        GPT.put64(&h, 72, 2)
        GPT.put32(&h, 80, 128)
        GPT.put32(&h, 84, 128)
        GPT.put32(&h, 88, GPT.crc32(entries))
        GPT.put32(&h, 16, GPT.crc32(h))
        var mbr = [UInt8](repeating: 0, count: 512)
        mbr[446 + 4] = 0xEE
        GPT.put32(&mbr, 446 + 8, 1)
        GPT.put32(&mbr, 446 + 12, UInt32(n - 1))
        mbr[510] = 0x55; mbr[511] = 0xAA
        try GPT.pwriteAll(fd, mbr, at: 0)
        try GPT.pwriteAll(fd, h + [UInt8](repeating: 0, count: 420), at: 512)
        try GPT.pwriteAll(fd, entries, at: 1024)
        var b = h
        GPT.put64(&b, 24, n - 1); GPT.put64(&b, 32, 1); GPT.put64(&b, 72, n - 33)
        GPT.put32(&b, 16, 0); GPT.put32(&b, 16, GPT.crc32(b))
        try GPT.pwriteAll(fd, entries, at: (n - 33) * 512)
        try GPT.pwriteAll(fd, b + [UInt8](repeating: 0, count: 420), at: (n - 1) * 512)
        return url
    }

    static func pattern(_ i: Int, first: Bool) -> [UInt8] { (0..<512).map { UInt8(truncatingIfNeeded: $0 &+ i * 31 &+ (first ? 7 : 101)) } }

    static func read(_ url: URL) throws -> GPT {
        let fd = open(url.path, O_RDONLY)
        defer { close(fd) }
        return try #require(try GPT.read(fd))
    }

    static func sector(_ url: URL, _ lba: UInt64) -> [UInt8] {
        let fd = open(url.path, O_RDONLY)
        defer { close(fd) }
        var b = [UInt8](repeating: 0, count: 512)
        _ = pread(fd, &b, 512, off_t(lba * 512))
        return b
    }

    /// 64 MiB "boot disk": iBoot container, main container, 8 MiB recovery at the end (4 KiB aligned).
    static func bootImage() throws -> URL {
        let n: UInt64 = 131_072
        return try makeImage(sectors: n, parts: [(iboot, 40, 2087, "iBootSystemContainer"),
                                                 (GPT.apfsType, 2088, 114_687, "Container"),
                                                 (GPT.recoveryType, 114_688, 131_031, "RecoveryOSContainer")])
    }

    @Test func readsTheLayout() throws {
        let url = try Self.bootImage()
        defer { try? FileManager.default.removeItem(at: url) }
        let t = try Self.read(url)
        #expect(t.partitions.map(\.name) == ["iBootSystemContainer", "Container", "RecoveryOSContainer"])
        #expect(t.partitions.last?.type == GPT.recoveryType && t.backupLBA == 131_071)
    }

    @Test func growMovesRecoveryToTheNewEnd() throws {
        let url = try Self.bootImage()
        defer { try? FileManager.default.removeItem(at: url) }
        let before = try Self.read(url).partitions
        let r = try DiskGrow.grow(url, to: .mib(96))
        #expect(r == DiskGrow.Result(partitioned: true, movedRecovery: true))
        let t = try Self.read(url)
        let n: UInt64 = 96 * 2048
        #expect(t.diskSectors == n && t.backupLBA == n - 1 && t.lastUsable == n - 34)
        let rec = try #require(t.partitions.last)
        #expect(rec.type == GPT.recoveryType && rec.sectors == before[2].sectors && rec.first % 8 == 0 && rec.last <= n - 34)
        #expect(rec.name == "RecoveryOSContainer")
        // Other partitions untouched; recovery contents moved with it.
        #expect(Array(t.partitions.prefix(2)) == Array(before.prefix(2)))
        #expect(Self.sector(url, rec.first) == Self.pattern(2, first: true))
        #expect(Self.sector(url, rec.last) == Self.pattern(2, first: false))
        #expect(Self.sector(url, before[1].first) == Self.pattern(1, first: true))
        // Backup header at the end parses as a mirror of the primary.
        let backup = Self.sector(url, n - 1)
        #expect(Array(backup[0..<8]) == Array("EFI PART".utf8) && GPT.u64(backup, 24) == n - 1 && GPT.u64(backup, 72) == n - 33)
        // Protective MBR covers the new size; no backup file left behind.
        #expect(GPT.u32(Self.sector(url, 0), 446 + 12) == UInt32(n - 1))
        #expect(!FileManager.default.fileExists(atPath: DiskGrow.backupURL(url).path))
    }

    @Test func smallGrowthOverlapsAndStillCopiesCorrectly() throws {
        let url = try Self.bootImage()
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try DiskGrow.grow(url, to: .mib(66))   // 2 MiB more: the new recovery range overlaps the old one
        let rec = try #require(try Self.read(url).partitions.last)
        #expect(Self.sector(url, rec.first) == Self.pattern(2, first: true))
        #expect(Self.sector(url, rec.last) == Self.pattern(2, first: false))
    }

    @Test func dataDiskKeepsPartitionsAndMovesBackupTable() throws {
        let url = try makeDataImage()
        defer { try? FileManager.default.removeItem(at: url) }
        let r = try DiskGrow.grow(url, to: .mib(48))
        #expect(r == DiskGrow.Result(partitioned: true, movedRecovery: false))
        let t = try Self.read(url)
        #expect(t.backupLBA == 48 * 2048 - 1 && t.partitions.last?.last == 63_000)
    }

    func makeDataImage() throws -> URL {
        try Self.makeImage(sectors: 65_536, parts: [(UUID(uuidString: "C12A7328-F81F-11D2-BA4B-00A0C93EC93B")!, 40, 2087, "EFI"),
                                                    (GPT.apfsType, 2088, 63_000, "Container")])
    }

    @Test func unformattedDiskJustGrows() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vmac-grow-\(UUID()).img")
        try MachineBuilder.createSparseDisk(at: url, size: .mib(10))
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try DiskGrow.grow(url, to: .mib(20)) == DiskGrow.Result(partitioned: false, movedRecovery: false))
        #expect((try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue == 20 << 20)
    }

    @Test func refusesShrinkAndDamagedTables() throws {
        let url = try Self.bootImage()
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: VMacError.self) { try DiskGrow.grow(url, to: .mib(32)) }
        // Corrupt the primary header's checksum: refuse, and leave the file as it was.
        let fd = open(url.path, O_RDWR)
        var bad: [UInt8] = [0xFF]
        _ = pwrite(fd, &bad, 1, 512 + 16)
        close(fd)
        #expect(throws: VMacError.self) { try DiskGrow.grow(url, to: .mib(96)) }
        #expect((try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue == 64 << 20)
    }

    @Test func interruptedGrowIsUndone() throws {
        let url = try Self.bootImage()
        defer { try? FileManager.default.removeItem(at: url) }
        try Snapshots.clone(url, to: DiskGrow.backupURL(url))
        let fd = open(url.path, O_RDWR); ftruncate(fd, 1 << 20); close(fd)   // "half-done" image
        #expect(try DiskGrow.recoverIfInterrupted(url))
        #expect(try Self.read(url).partitions.count == 3)
        #expect(!FileManager.default.fileExists(atPath: DiskGrow.backupURL(url).path))
    }
}

@Suite struct GuestTasksTests {
    @Test func labelsAreUnique() {
        var s = StorageSpec()
        s.data = [DiskSpec(size: .gib(10), label: "VMac Data"), DiskSpec(size: .gib(10), label: "VMac Data"), DiskSpec(size: .gib(10))]
        #expect(s.guestLabels == ["VMac Data", "VMac Data 2", "VMac Data 3"])
    }

    @Test func scriptHasOnlyThePendingSteps() {
        var c = VMConfig(name: "x")
        c.storage.data = [DiskSpec(size: .gib(10), label: "Builds")]
        let format = GuestTasks(disks: true).script(c)
        #expect(format.contains("format_disk 'Builds' 10737418240 'Storage'") && !format.contains("resizeContainer") && !format.contains("AppleLocale"))
        let grow = GuestTasks(grow: true).script(c)
        #expect(grow.contains("resizeContainer") && grow.contains("'/Volumes/Builds'") && !grow.contains("format_disk "))
        #expect(GuestTasks(setup: true).script(c).contains("AppleLocale"))
        #expect(GuestTasks().isEmpty && !GuestTasks(grow: true).isEmpty)
    }
}
