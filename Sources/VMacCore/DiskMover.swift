import Foundation
import Darwin

/// Moving disk images between drives (PLAN.md §12b S1).
///
/// Disk images are sparse: a 64G image may hold 30G of data. `clonefile` only works within one volume, so
/// across drives the copy walks the data regions (SEEK_DATA/SEEK_HOLE) and skips holes and all-zero
/// chunks. Snapshots are APFS clones of their disk; copying each one whole would double the space, so a
/// moved snapshot is made as a clone of the moved disk and then patched with only the chunks that differ.
public enum DiskMover {
    static let chunk = 8 << 20          // copy buffer
    static let patchChunk = 1 << 20     // granularity of snapshot diffs

    /// Space a (sparse) file really takes on disk.
    public static func allocated(_ url: URL) -> ByteSize {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return ByteSize(bytes: 0) }
        return ByteSize(bytes: UInt64(st.st_blocks) * 512)
    }

    /// Byte ranges of `fd` that hold data (everything else reads as zeros).
    static func dataRanges(_ fd: Int32, size: off_t) -> [Range<off_t>] {
        var out: [Range<off_t>] = []
        var off: off_t = 0
        while off < size {
            let start = lseek(fd, off, SEEK_DATA)
            if start < 0 { break }   // ENXIO: only a hole remains
            var end = lseek(fd, start, SEEK_HOLE)
            if end < 0 || end > size { end = size }
            if end <= start { break }
            out.append(start..<end)
            off = end
        }
        // A file system without hole reporting gives one range: the whole file.
        return out
    }

    static func isZero(_ p: UnsafeRawBufferPointer) -> Bool {
        // Word-wise scan; buffers are page-aligned multiples of 8.
        let words = p.bindMemory(to: UInt64.self)
        for w in words where w != 0 { return false }
        for i in (words.count * 8)..<p.count where p[i] != 0 { return false }
        return true
    }

    static func open(_ url: URL, _ flags: Int32, mode: mode_t = 0o644) throws -> Int32 {
        let fd = Darwin.open(url.path, flags, mode)
        guard fd >= 0 else { throw VMacError(.io, "can't open \(url.path): \(String(cString: strerror(errno)))") }
        _ = fcntl(fd, F_NOCACHE, 1)   // don't push gigabytes through the host's page cache
        return fd
    }

    static func preadFull(_ fd: Int32, _ buf: UnsafeMutableRawPointer, _ n: Int, _ off: off_t) throws -> Int {
        var done = 0
        while done < n {
            let r = pread(fd, buf + done, n - done, off + off_t(done))
            if r < 0 { if errno == EINTR { continue }; throw VMacError(.io, "read failed: \(String(cString: strerror(errno)))") }
            if r == 0 { break }
            done += r
        }
        return done
    }

    static func pwriteFull(_ fd: Int32, _ buf: UnsafeRawPointer, _ n: Int, _ off: off_t) throws {
        var done = 0
        while done < n {
            let r = pwrite(fd, buf + done, n - done, off + off_t(done))
            if r < 0 {
                if errno == EINTR { continue }
                let msg = errno == ENOSPC ? "the target drive is full" : String(cString: strerror(errno))
                throw VMacError(.storage, "write failed: \(msg)")
            }
            done += r
        }
    }

    /// Copies a sparse file, keeping holes (and turning all-zero chunks into holes). `progress(done, total)`
    /// counts data bytes.
    public static func sparseCopy(from src: URL, to dst: URL, progress: (UInt64, UInt64) -> Void = { _, _ in }) throws {
        let fin = try open(src, O_RDONLY)
        defer { close(fin) }
        var st = stat()
        fstat(fin, &st)
        let size = st.st_size
        let fout = try open(dst, O_WRONLY | O_CREAT | O_EXCL)
        defer { close(fout) }
        guard ftruncate(fout, size) == 0 else { throw VMacError(.io, "can't size \(dst.path): \(String(cString: strerror(errno)))") }

        let ranges = dataRanges(fin, size: size)
        let total = ranges.reduce(UInt64(0)) { $0 + UInt64($1.count) }
        var done: UInt64 = 0
        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16384)
        defer { buf.deallocate() }
        for r in ranges {
            var off = r.lowerBound
            while off < r.upperBound {
                let n = Int(min(off_t(chunk), r.upperBound - off))
                let got = try preadFull(fin, buf, n, off)
                if got > 0, !isZero(UnsafeRawBufferPointer(start: buf, count: got)) {
                    try pwriteFull(fout, buf, got, off)
                }
                off += off_t(n)
                done += UInt64(n)
                progress(done, total)
            }
        }
        guard fsync(fout) == 0 else { throw VMacError(.io, "fsync failed: \(String(cString: strerror(errno)))") }
    }

    /// Checks that `b` has the same contents as `a` (reading only `a`'s data regions; elsewhere both must be
    /// zero, and `b` was written from `a`, so its extra data would be a bug we'd catch via size).
    public static func verify(_ a: URL, equals b: URL, progress: (UInt64, UInt64) -> Void = { _, _ in }) throws -> Bool {
        let fa = try open(a, O_RDONLY), fb = try open(b, O_RDONLY)
        defer { close(fa); close(fb) }
        var sa = stat(), sb = stat()
        fstat(fa, &sa); fstat(fb, &sb)
        guard sa.st_size == sb.st_size else { return false }
        let ranges = dataRanges(fa, size: sa.st_size)
        let total = ranges.reduce(UInt64(0)) { $0 + UInt64($1.count) }
        var done: UInt64 = 0
        let ba = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16384)
        let bb = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16384)
        defer { ba.deallocate(); bb.deallocate() }
        for r in ranges {
            var off = r.lowerBound
            while off < r.upperBound {
                let n = Int(min(off_t(chunk), r.upperBound - off))
                let x = try preadFull(fa, ba, n, off), y = try preadFull(fb, bb, n, off)
                guard x == y, memcmp(ba, bb, x) == 0 else { return false }
                off += off_t(n)
                done += UInt64(n)
                progress(done, total)
            }
        }
        return true
    }

    /// Makes `dst` a copy of `snapshot` that shares blocks with `base` (a copy of `snapshotBase` on the target
    /// drive): clone `base`, then write only the chunks where `snapshot` differs from `snapshotBase`.
    public static func clonePatch(snapshot: URL, snapshotBase: URL, base: URL, to dst: URL,
                                  progress: (UInt64, UInt64) -> Void = { _, _ in }) throws -> ByteSize {
        guard clonefile(base.path, dst.path, 0) == 0 else {
            throw VMacError(.storage, "clone failed: \(String(cString: strerror(errno)))")
        }
        let fs = try open(snapshot, O_RDONLY), fc = try open(snapshotBase, O_RDONLY)
        defer { close(fs); close(fc) }
        let fd = try open(dst, O_RDWR)
        defer { close(fd) }
        var ss = stat(), sc = stat()
        fstat(fs, &ss); fstat(fc, &sc)
        if ss.st_size != sc.st_size { guard ftruncate(fd, ss.st_size) == 0 else { throw VMacError(.io, "can't size \(dst.path)") } }

        // Chunks to compare: wherever either side has data.
        let size = max(ss.st_size, sc.st_size)
        let ranges = merge(dataRanges(fs, size: ss.st_size) + dataRanges(fc, size: sc.st_size), align: off_t(patchChunk), limit: size)
        let total = ranges.reduce(UInt64(0)) { $0 + UInt64($1.count) }
        var done: UInt64 = 0, written: UInt64 = 0
        let bs = UnsafeMutableRawPointer.allocate(byteCount: patchChunk, alignment: 16384)
        let bc = UnsafeMutableRawPointer.allocate(byteCount: patchChunk, alignment: 16384)
        defer { bs.deallocate(); bc.deallocate() }
        for r in ranges {
            var off = r.lowerBound
            while off < r.upperBound {
                let n = Int(min(off_t(patchChunk), r.upperBound - off))
                let x = try preadFull(fs, bs, n, off)
                let y = try preadFull(fc, bc, n, off)
                if x < n { memset(bs + x, 0, n - x) }
                if y < n { memset(bc + y, 0, n - y) }
                if memcmp(bs, bc, n) != 0 {
                    if isZero(UnsafeRawBufferPointer(start: bs, count: n)), punchHole(fd, off, n) {
                        // keeps the snapshot sparse
                    } else {
                        try pwriteFull(fd, bs, n, off)
                    }
                    written += UInt64(n)
                }
                off += off_t(n)
                done += UInt64(n)
                progress(done, total)
            }
        }
        guard fsync(fd) == 0 else { throw VMacError(.io, "fsync failed: \(String(cString: strerror(errno)))") }
        return ByteSize(bytes: written)
    }

    static func punchHole(_ fd: Int32, _ off: off_t, _ len: Int) -> Bool {
        var p = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off, fp_length: off_t(len))
        return fcntl(fd, F_PUNCHHOLE, &p) == 0
    }

    /// Sorted, merged ranges, widened to `align` boundaries and clipped to `limit`.
    static func merge(_ rs: [Range<off_t>], align: off_t, limit: off_t) -> [Range<off_t>] {
        let widened = rs.map { (($0.lowerBound / align) * align)..<min(limit, (($0.upperBound + align - 1) / align) * align) }
            .sorted { $0.lowerBound < $1.lowerBound }
        var out: [Range<off_t>] = []
        for r in widened {
            if let last = out.last, r.lowerBound <= last.upperBound {
                out[out.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                out.append(r)
            }
        }
        return out
    }
}

/// Where suspend writes the saved state (PLAN.md §12b S4): the fastest drive this VM already uses that has
/// room for the guest's whole memory, or the drive named in performance.stateDrive.
public enum StatePlacement {
    public static func choose(_ bundle: VMBundle, cfg: VMConfig, drives: [Drive]) throws -> URL {
        let need = cfg.memory
        guard let home = DriveScanner.drive(containing: bundle.root, in: drives) else { return bundle.defaultStateURL }
        var candidates: [Drive] = [home]
        if cfg.performance.stateDrive != "auto" {
            guard let d = StoragePool.match(cfg.performance.stateDrive, in: drives) else {
                throw VMacError(.storage, "performance.stateDrive '\(cfg.performance.stateDrive)' isn't connected",
                                hint: "connect it, or `vmac config set performance.stateDrive=auto`")
            }
            candidates = [d]
        } else {
            for disk in [cfg.storage.boot] + cfg.storage.data {
                if let u = try? bundle.resolve(disk, drives: drives), let d = DriveScanner.drive(containing: u, in: drives),
                   !candidates.contains(where: { $0.volumeUUID == d.volumeUUID }) { candidates.append(d) }
            }
        }
        let fits = candidates.filter { $0.usable >= need && !$0.isReadOnly && $0.isLocal }
        let pick = fits.max { $0.score < $1.score }
            ?? candidates.filter { $0.available >= need + .gib(1) }.max { $0.available < $1.available }
        guard let d = pick else {
            let s = candidates.map { "\($0.name): \($0.available) free" }.joined(separator: ", ")
            throw VMacError(.storage, "not enough space to suspend: the saved state can be as large as the VM's memory (\(need)); \(s)",
                            hint: "free some space, or `vmac stop --shutdown`")
        }
        return location(on: d, home: home, bundle: bundle, cfg: cfg)
    }

    static func location(on d: Drive, home: Drive, bundle: VMBundle, cfg: VMConfig) -> URL {
        if d.volumeUUID == home.volumeUUID { return bundle.defaultStateURL }
        return Paths.storageRoot(on: d).appendingPathComponent(cfg.uuid.uuidString).appendingPathComponent("state.vzvmsave")
    }
}
