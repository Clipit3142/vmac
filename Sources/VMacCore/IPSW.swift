import Foundation
import Virtualization

/// macOS restore images: Apple's catalog, a per-drive cache, and resumable downloads.
public enum IPSW {
    public struct Remote: Sendable {
        public var url: URL
        public var build: String
        public var version: String
        public var minCPU: Int
        public var minMemory: ByteSize
        public var size: ByteSize?
    }

    public struct Cached: Sendable {
        public var url: URL
        public var build: String
        public var size: ByteSize
        public var drive: Drive
    }

    /// Latest image this host supports, straight from Apple (needs the virtualization entitlement).
    @MainActor
    public static func latest() async throws -> Remote {
        let img: VZMacOSRestoreImage
        do { img = try await VZMacOSRestoreImage.latestSupported } catch {
            throw VMacError(.virtualization, "couldn't load Apple's restore image catalog: \(error.localizedDescription)",
                            hint: "check the internet connection; the binary must be signed with com.apple.security.virtualization (scripts/build.sh does this)")
        }
        guard let req = img.mostFeaturefulSupportedConfiguration else {
            throw VMacError(.virtualization, "the latest macOS (\(img.buildVersion)) is not supported on this Mac")
        }
        let v = img.operatingSystemVersion
        return Remote(url: img.url, build: img.buildVersion, version: "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
                      minCPU: req.minimumSupportedCPUCount, minMemory: ByteSize(bytes: req.minimumSupportedMemorySize),
                      size: try? await contentLength(img.url))
    }

    static func contentLength(_ url: URL) async throws -> ByteSize? {
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        let (_, resp) = try await URLSession.shared.data(for: req)
        let n = (resp as? HTTPURLResponse)?.expectedContentLength ?? -1
        return n > 0 ? ByteSize(bytes: UInt64(n)) : nil
    }

    /// Every complete `<build>.ipsw` in the cache folder of any mounted drive.
    public static func cached(drives: [Drive]) -> [Cached] {
        var out: [Cached] = []
        for d in drives {
            let dir = Paths.ipswCache(on: d)
            guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { continue }
            for u in items where u.pathExtension == "ipsw" {
                let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0
                out.append(Cached(url: u, build: u.deletingPathExtension().lastPathComponent, size: ByteSize(bytes: UInt64(size)), drive: d))
            }
        }
        return out
    }

    /// A partial download (`<build>.ipsw.part`) on any drive, so an interrupted download resumes in place.
    public static func partial(build: String, drives: [Drive]) -> (URL, Drive)? {
        for d in drives {
            let u = Paths.ipswCache(on: d).appendingPathComponent("\(build).ipsw.part")
            if FileManager.default.fileExists(atPath: u.path) { return (u, d) }
        }
        return nil
    }

    /// Downloads with curl (ships with macOS): resumable, retries, progress bar on the terminal.
    public static func download(_ remote: Remote, to drive: Drive) throws -> URL {
        let dir = Paths.ipswCache(on: drive)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let final = dir.appendingPathComponent("\(remote.build).ipsw")
        let part = dir.appendingPathComponent("\(remote.build).ipsw.part")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        p.arguments = ["-fL", "--retry", "10", "--retry-delay", "5", "-C", "-", "--progress-bar", "-o", part.path, remote.url.absoluteString]
        p.standardInput = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw VMacError(.io, "download failed (curl exit \(p.terminationStatus)); rerun the same command to resume")
        }
        if let expected = remote.size {
            let got = (try? FileManager.default.attributesOfItem(atPath: part.path)[.size] as? UInt64) ?? 0
            guard got == expected.bytes else {
                throw VMacError(.io, "download is \(ByteSize(bytes: got)), expected \(expected); rerun to resume")
            }
        }
        try FileManager.default.moveItem(at: part, to: final)
        _ = try? Shell.run("/usr/bin/tmutil", ["addexclusion", final.path])
        return final
    }
}
