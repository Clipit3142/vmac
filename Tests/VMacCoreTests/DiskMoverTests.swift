import Foundation
import Testing
@testable import VMacCore

@Suite struct DiskMoverTests {
    let dir: URL

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vmac-move-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    /// A 256 MiB sparse file with data at a few offsets.
    func makeSparse(_ name: String, writes: [(Int, UInt8, Int)]) throws -> URL {
        let url = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url)
        try h.truncate(atOffset: 256 << 20)
        for (off, byte, len) in writes {
            try h.seek(toOffset: UInt64(off))
            h.write(Data(repeating: byte, count: len))
        }
        try h.synchronize()
        try h.close()
        return url
    }

    func bytes(_ u: URL, _ off: Int, _ n: Int) throws -> Data {
        let h = try FileHandle(forReadingFrom: u)
        defer { try? h.close() }
        try h.seek(toOffset: UInt64(off))
        return h.readData(ofLength: n)
    }

    @Test func sparseCopyKeepsHolesAndData() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try makeSparse("src.img", writes: [(0, 0xAA, 1 << 20), (100 << 20, 0x55, 3 << 20), (200 << 20, 0, 4 << 20)])
        let dst = dir.appendingPathComponent("dst.img")
        var last: (UInt64, UInt64) = (0, 0)
        try DiskMover.sparseCopy(from: src, to: dst) { last = ($0, $1) }
        #expect(last.0 == last.1 && last.1 > 0)
        #expect(try FileManager.default.attributesOfItem(atPath: dst.path)[.size] as? UInt64 == 256 << 20)
        #expect(try bytes(dst, 100 << 20, 16) == Data(repeating: 0x55, count: 16))
        #expect(try bytes(dst, 50 << 20, 16) == Data(repeating: 0, count: 16))
        #expect(try DiskMover.verify(src, equals: dst))
        // Only the 4 MiB of real data takes space (the written zeros became a hole).
        #expect(DiskMover.allocated(dst).bytes < 6 << 20)
        // A difference is caught.
        let h = try FileHandle(forWritingTo: dst)
        try h.seek(toOffset: UInt64(100 << 20) + 5); h.write(Data([1])); try h.close()
        #expect(try DiskMover.verify(src, equals: dst) == false)
    }

    @Test func clonePatchRebuildsASnapshotFromTheMovedDisk() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        // "current" disk, and a snapshot that differs: other data at 10M, extra data at 150M, and a hole at 0
        // where current has data.
        let current = try makeSparse("boot.img", writes: [(0, 0x11, 2 << 20), (10 << 20, 0x22, 2 << 20)])
        let snap = try makeSparse("snap.img", writes: [(10 << 20, 0x33, 1 << 20), (11 << 20, 0x22, 1 << 20), (150 << 20, 0x44, 1 << 20)])
        let moved = dir.appendingPathComponent("moved-boot.img")
        try DiskMover.sparseCopy(from: current, to: moved)
        let movedSnap = dir.appendingPathComponent("moved-snap.img")
        let written = try DiskMover.clonePatch(snapshot: snap, snapshotBase: current, base: moved, to: movedSnap)
        #expect(try DiskMover.verify(snap, equals: movedSnap))
        #expect(try bytes(movedSnap, 0, 16) == Data(repeating: 0, count: 16))
        #expect(try bytes(movedSnap, (10 << 20) + (1 << 20), 16) == Data(repeating: 0x22, count: 16))   // shared with current
        #expect(written.bytes == 4 << 20)   // 2 chunks at 0, 1 at 10M, 1 at 150M; the second 10M chunk is shared
        // The moved disk itself is untouched by patching its clone.
        #expect(try DiskMover.verify(current, equals: moved))
    }

    @Test func mergeAlignsAndJoins() {
        let r = DiskMover.merge([5..<10, 0..<3, 2048..<2049], align: 1024, limit: 4096)
        #expect(r == [0..<1024, 2048..<3072])
    }
}
