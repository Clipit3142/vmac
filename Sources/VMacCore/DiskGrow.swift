import Foundation
import Darwin

/// The GUID partition table of a disk image (512-byte sectors, as Virtualization.framework presents them).
public struct GPT: Sendable {
    public static let sector = 512
    /// A macOS guest's recovery container; it sits at the end of the boot disk, after the main container.
    public static let recoveryType = UUID(uuidString: "52637672-7900-11AA-AA11-00306543ECAC")!
    public static let apfsType = UUID(uuidString: "7C3457EF-0000-11AA-AA11-00306543ECAC")!

    public struct Partition: Sendable, Equatable {
        public var index: Int
        public var type: UUID
        public var first: UInt64
        public var last: UInt64
        public var name: String
        public var sectors: UInt64 { last - first + 1 }
    }

    var header: [UInt8]          // primary header (headerSize bytes)
    var entries: [UInt8]         // the whole entry array
    public var diskSectors: UInt64
    public var partitions: [Partition]

    var entryCount: Int { Int(Self.u32(header, 80)) }
    var entrySize: Int { Int(Self.u32(header, 84)) }
    var entriesLBA: UInt64 { Self.u64(header, 72) }
    public var lastUsable: UInt64 { Self.u64(header, 48) }
    public var backupLBA: UInt64 { Self.u64(header, 32) }

    /// Reads the primary table; nil when the image has no GPT (e.g. a data disk the guest hasn't formatted).
    public static func read(_ fd: Int32) throws -> GPT? {
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw VMacError(.io, "can't stat disk image") }
        let size = UInt64(st.st_size)
        guard size >= 64 * UInt64(sector) else { return nil }
        var h = [UInt8](repeating: 0, count: sector)
        guard pread(fd, &h, sector, off_t(sector)) == sector, Array(h[0..<8]) == Array("EFI PART".utf8) else { return nil }
        let hsz = Int(u32(h, 12))
        guard (92...sector).contains(hsz) else { throw VMacError(.storage, "unusual partition table header (size \(hsz))") }
        h = Array(h[0..<hsz])
        var check = h
        put32(&check, 16, 0)
        guard crc32(check) == u32(h, 16) else { throw VMacError(.storage, "the partition table header is damaged (checksum mismatch)") }
        let n = Int(u32(h, 80)), esz = Int(u32(h, 84))
        guard n > 0, n <= 1024, esz >= 128, esz <= 1024 else { throw VMacError(.storage, "unusual partition table (\(n) entries of \(esz) bytes)") }
        var e = [UInt8](repeating: 0, count: n * esz)
        guard pread(fd, &e, e.count, off_t(u64(h, 72)) * off_t(sector)) == e.count else { throw VMacError(.io, "can't read the partition entries") }
        guard crc32(e) == u32(h, 88) else { throw VMacError(.storage, "the partition entries are damaged (checksum mismatch)") }
        var parts: [Partition] = []
        for i in 0..<n {
            let s = Array(e[i * esz..<(i + 1) * esz])
            guard !s[0..<16].allSatisfy({ $0 == 0 }) else { continue }
            let type = uuid(s, 0)
            let nameUnits = stride(from: 56, to: 128, by: 2).map { UInt16(s[$0]) | UInt16(s[$0 + 1]) << 8 }.prefix { $0 != 0 }
            parts.append(Partition(index: i, type: type, first: u64(s, 32), last: u64(s, 40), name: String(decoding: nameUnits, as: UTF16.self)))
        }
        return GPT(header: h, entries: e, diskSectors: size / UInt64(sector), partitions: parts.sorted { $0.first < $1.first })
    }

    /// Rewrites both tables for a disk of `sectors` sectors (primary at LBA 1, backup at the end) and the
    /// protective MBR's size field.
    func write(_ fd: Int32, sectors n: UInt64) throws {
        let esz = entrySize, count = entryCount
        let entrySectors = UInt64((count * esz + Self.sector - 1) / Self.sector)
        let ecrc = Self.crc32(entries)
        var p = header
        Self.put64(&p, 24, 1)
        Self.put64(&p, 32, n - 1)
        Self.put64(&p, 48, n - 2 - entrySectors)
        Self.put32(&p, 88, ecrc)
        Self.put32(&p, 16, 0)
        Self.put32(&p, 16, Self.crc32(p))
        var b = p
        Self.put64(&b, 24, n - 1)
        Self.put64(&b, 32, 1)
        Self.put64(&b, 72, n - 1 - entrySectors)
        Self.put32(&b, 16, 0)
        Self.put32(&b, 16, Self.crc32(b))

        func pad(_ x: [UInt8]) -> [UInt8] { x + [UInt8](repeating: 0, count: Self.sector - x.count) }
        try Self.pwriteAll(fd, entries, at: (n - 1 - entrySectors) * UInt64(Self.sector))
        try Self.pwriteAll(fd, pad(b), at: (n - 1) * UInt64(Self.sector))
        try Self.pwriteAll(fd, entries, at: entriesLBA * UInt64(Self.sector))
        try Self.pwriteAll(fd, pad(p), at: UInt64(Self.sector))
        // Protective MBR: partition 1's sector count (capped at 32 bits).
        var mbr = [UInt8](repeating: 0, count: Self.sector)
        if pread(fd, &mbr, Self.sector, 0) == Self.sector, mbr[510] == 0x55, mbr[511] == 0xAA, mbr[446 + 4] == 0xEE {
            Self.put32(&mbr, 446 + 12, UInt32(min(n - 1, UInt64(UInt32.max))))
            try Self.pwriteAll(fd, mbr, at: 0)
        }
    }

    mutating func move(_ p: Partition, to first: UInt64) {
        let off = p.index * entrySize
        Self.put64(&entries, off + 32, first)
        Self.put64(&entries, off + 40, first + p.sectors - 1)
        if let i = partitions.firstIndex(of: p) {
            partitions[i].first = first
            partitions[i].last = first + p.sectors - 1
        }
    }

    // MARK: bytes

    static func u32(_ b: [UInt8], _ o: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(b[o + $1]) << (8 * $1) } }
    static func u64(_ b: [UInt8], _ o: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(b[o + $1]) << (8 * $1) } }
    static func put32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) { for i in 0..<4 { b[o + i] = UInt8(truncatingIfNeeded: v >> (8 * i)) } }
    static func put64(_ b: inout [UInt8], _ o: Int, _ v: UInt64) { for i in 0..<8 { b[o + i] = UInt8(truncatingIfNeeded: v >> (8 * i)) } }
    /// GPT GUIDs are stored with the first three fields little-endian.
    static func uuid(_ b: [UInt8], _ o: Int) -> UUID {
        let x = Array(b[o..<o + 16])
        let order = [3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15]
        let m = order.map { x[$0] }
        return UUID(uuid: (m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8], m[9], m[10], m[11], m[12], m[13], m[14], m[15]))
    }
    static func guidBytes(_ u: UUID) -> [UInt8] {
        let t = u.uuid
        let a = [t.0, t.1, t.2, t.3, t.4, t.5, t.6, t.7, t.8, t.9, t.10, t.11, t.12, t.13, t.14, t.15]
        return [3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15].map { a[$0] }
    }

    static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }
    static func crc32(_ b: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for x in b { c = crcTable[Int((c ^ UInt32(x)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }

    static func pwriteAll(_ fd: Int32, _ b: [UInt8], at off: UInt64) throws {
        try b.withUnsafeBytes { try DiskMover.pwriteFull(fd, $0.baseAddress!, $0.count, off_t(off)) }
    }
}

/// Growing a disk image (PLAN.md §4 `vmac disk grow`). The image gets bigger on the host; the guest then
/// grows its APFS container into the new space (a guest step at the next boot, see GuestTasks).
///
/// A macOS boot disk is [iBoot system container][main APFS container][recovery container]: new space added
/// at the end would sit behind the recovery container, out of the main container's reach. So the recovery
/// container moves to the new end first (its bytes, type, ID and name intact), and both partition tables
/// are rewritten. A copy-on-write backup of the image is taken first and put back on any failure, including
/// after a crash (`recoverIfInterrupted`).
public enum DiskGrow {
    public struct Result: Sendable, Equatable {
        /// The image had a partition table (false: a data disk the guest never formatted; just made bigger).
        public var partitioned: Bool
        public var movedRecovery: Bool
    }

    public static func backupURL(_ image: URL) -> URL { image.appendingPathExtension("grow-backup") }

    /// Puts the backup from an interrupted grow back in place. Returns true if it did.
    @discardableResult
    public static func recoverIfInterrupted(_ image: URL) throws -> Bool {
        let b = backupURL(image)
        guard FileManager.default.fileExists(atPath: b.path) else { return false }
        _ = try FileManager.default.replaceItemAt(image, withItemAt: b)
        return true
    }

    /// Checks the layout without changing anything (so `vmac disk grow` can refuse before touching the file).
    public static func check(_ image: URL) throws -> GPT? {
        let fd = try DiskMover.open(image, O_RDONLY)
        defer { close(fd) }
        guard let t = try GPT.read(fd) else { return nil }
        try validate(t)
        return t
    }

    static func validate(_ t: GPT) throws {
        guard t.backupLBA == t.diskSectors - 1 else {
            throw VMacError(.storage, "the disk's backup partition table isn't at its end (was it resized outside vmac?)")
        }
        for (a, b) in zip(t.partitions, t.partitions.dropFirst()) where a.last >= b.first {
            throw VMacError(.storage, "the disk has overlapping partitions")
        }
        if let last = t.partitions.last, last.last > t.lastUsable {
            throw VMacError(.storage, "a partition runs past the end of the disk")
        }
    }

    public static func grow(_ image: URL, to newSize: ByteSize, progress: (UInt64, UInt64) -> Void = { _, _ in }) throws -> Result {
        try recoverIfInterrupted(image)
        let oldSize = UInt64((try? FileManager.default.attributesOfItem(atPath: image.path)[.size] as? NSNumber)??.uint64Value ?? 0)
        let target = (newSize.bytes + (1 << 20) - 1) / (1 << 20) * (1 << 20)   // whole MiB
        guard target > oldSize else {
            throw VMacError(.usage, "the disk is already \(ByteSize(bytes: oldSize)); it can only grow (shrinking isn't supported)")
        }
        _ = try check(image)

        let backup = backupURL(image)
        try Snapshots.clone(image, to: backup)
        do {
            let r = try growInPlace(image, from: oldSize, to: target, progress: progress)
            try FileManager.default.removeItem(at: backup)
            return r
        } catch {
            _ = try? FileManager.default.replaceItemAt(image, withItemAt: backup)
            throw error
        }
    }

    static func growInPlace(_ image: URL, from oldSize: UInt64, to target: UInt64, progress: (UInt64, UInt64) -> Void) throws -> Result {
        let fd = try DiskMover.open(image, O_RDWR)
        defer { close(fd) }
        let table = try GPT.read(fd)
        guard ftruncate(fd, off_t(target)) == 0 else { throw VMacError(.storage, "can't enlarge the image: \(String(cString: strerror(errno)))") }
        guard var t = table else {
            _ = fcntl(fd, F_FULLFSYNC)
            return Result(partitioned: false, movedRecovery: false)
        }
        let ss = UInt64(GPT.sector)
        let n = target / ss
        let entrySectors = UInt64((t.entryCount * t.entrySize + GPT.sector - 1) / GPT.sector)
        let newLastUsable = n - 2 - entrySectors
        var moved = false
        if let rec = t.partitions.last, rec.type == GPT.recoveryType {
            // Same 4 KiB alignment as the installer used, as close to the new end as fits.
            let newFirst = (newLastUsable + 1 - rec.sectors) / 8 * 8
            let src = rec.first * ss, dst = newFirst * ss, len = rec.sectors * ss
            try copyRange(fd, from: src, to: dst, length: len, destinationIsEmpty: dst >= oldSize, progress: progress)
            // Free the old copy on the host (and the old backup table behind it).
            let freeEnd = min(dst, oldSize)
            if freeEnd > src { punchHole(fd, from: src, to: freeEnd) }
            t.move(rec, to: newFirst)
            moved = true
        } else if oldSize > 33 * ss {
            punchHole(fd, from: (oldSize / ss - 1 - entrySectors) * ss, to: oldSize)   // the old backup table
        }
        try t.write(fd, sectors: n)
        guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { throw VMacError(.io, "couldn't flush the image") }

        // Read back: the tables must parse, and the recovery container must hold the same bytes as before.
        guard let back = try GPT.read(fd), back.diskSectors == n, back.lastUsable == newLastUsable,
              back.partitions.count == t.partitions.count else {
            throw VMacError(.storage, "the rewritten partition table didn't read back correctly")
        }
        if moved, let rec = table?.partitions.last, let now = back.partitions.last {
            let orig = try DiskMover.open(backupURL(image), O_RDONLY)
            defer { close(orig) }
            guard try sameBytes(orig, at: rec.first * ss, fd, at: now.first * ss, length: rec.sectors * ss) else {
                throw VMacError(.storage, "the moved recovery container doesn't match the original")
            }
        }
        return Result(partitioned: true, movedRecovery: moved)
    }

    /// Copies `length` bytes within one file. Moving to a higher offset, so copy from the end backwards when the
    /// ranges overlap. When the destination is freshly added (all zeros), zero chunks are skipped to keep it sparse.
    static func copyRange(_ fd: Int32, from src: UInt64, to dst: UInt64, length: UInt64, destinationIsEmpty: Bool,
                          progress: (UInt64, UInt64) -> Void) throws {
        let chunk = UInt64(DiskMover.chunk)
        let buf = UnsafeMutableRawPointer.allocate(byteCount: Int(chunk), alignment: 16384)
        defer { buf.deallocate() }
        var done: UInt64 = 0
        var off = length
        while off > 0 {
            let n = min(chunk, off)
            off -= n
            let got = try DiskMover.preadFull(fd, buf, Int(n), off_t(src + off))
            if got < Int(n) { memset(buf + got, 0, Int(n) - got) }
            if !(destinationIsEmpty && DiskMover.isZero(UnsafeRawBufferPointer(start: buf, count: Int(n)))) {
                try DiskMover.pwriteFull(fd, buf, Int(n), off_t(dst + off))
            }
            done += n
            progress(done, length)
        }
    }

    static func punchHole(_ fd: Int32, from a: UInt64, to b: UInt64) {
        let start = (a + 4095) / 4096 * 4096, end = b / 4096 * 4096
        guard end > start else { return }
        var p = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off_t(start), fp_length: off_t(end - start))
        _ = fcntl(fd, F_PUNCHHOLE, &p)
    }

    static func sameBytes(_ a: Int32, at ao: UInt64, _ b: Int32, at bo: UInt64, length: UInt64) throws -> Bool {
        let chunk = DiskMover.chunk
        let x = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16384)
        let y = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16384)
        defer { x.deallocate(); y.deallocate() }
        var off: UInt64 = 0
        while off < length {
            let n = Int(min(UInt64(chunk), length - off))
            let ra = try DiskMover.preadFull(a, x, n, off_t(ao + off))
            let rb = try DiskMover.preadFull(b, y, n, off_t(bo + off))
            if ra != rb || memcmp(x, y, ra) != 0 { return false }
            off += UInt64(n)
        }
        return true
    }
}
