import Foundation

public enum Paths {
    /// ~/.vmac (override with VMAC_HOME, used by tests).
    public static var vmacHome: URL {
        if let h = ProcessInfo.processInfo.environment["VMAC_HOME"], !h.isEmpty { return URL(fileURLWithPath: h) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".vmac")
    }

    public static func ensureVmacHome() throws {
        try FileManager.default.createDirectory(at: vmacHome, withIntermediateDirectories: true)
    }

    /// Per-drive storage root for disk images and installer cache. `.noindex` keeps Spotlight out.
    public static func storageRoot(on drive: Drive) -> URL {
        if drive.mountPath == "/" {
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/vmac/storage.noindex")
        }
        return URL(fileURLWithPath: drive.mountPath).appendingPathComponent(".vmac-storage.noindex")
    }

    public static func ipswCache(on drive: Drive) -> URL {
        storageRoot(on: drive).appendingPathComponent("ipsw")
    }

    public static func expandTilde(_ p: String) -> String { (p as NSString).expandingTildeInPath }
    /// The reverse, for display: /Users/me/x → ~/x.
    public static func tildify(_ p: String) -> String { (p as NSString).abbreviatingWithTildeInPath }
}

/// The files that make up one VM folder (PLAN.md §3.1).
public struct VMBundle: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root.standardizedFileURL }

    public var configURL: URL { root.appendingPathComponent(VMConfig.fileName) }
    public var credentialsURL: URL { root.appendingPathComponent("credentials.json") }
    public var dotDir: URL { root.appendingPathComponent(".vmac") }
    public var auxURL: URL { dotDir.appendingPathComponent("aux.img") }
    public var hardwareModelURL: URL { dotDir.appendingPathComponent("hardware-model.bin") }
    public var machineIDURL: URL { dotDir.appendingPathComponent("machine-id.bin") }
    public var sshDir: URL { dotDir.appendingPathComponent("ssh") }
    public var sshKeyURL: URL { sshDir.appendingPathComponent("id_ed25519") }
    /// The suspended session's saved state. Usually in .vmac/, but suspend may put it on a faster or roomier
    /// drive (PLAN.md §12b S4); .vmac/state.location then holds its absolute path.
    public var stateURL: URL {
        if let p = try? String(contentsOf: stateLocationURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), p.hasPrefix("/") {
            return URL(fileURLWithPath: p)
        }
        return defaultStateURL
    }
    public var defaultStateURL: URL { dotDir.appendingPathComponent("state.vzvmsave") }
    public var stateLocationURL: URL { dotDir.appendingPathComponent("state.location") }
    public var hasSavedState: Bool { FileManager.default.fileExists(atPath: stateURL.path) }

    /// Deletes the saved state wherever it is.
    public func discardState() {
        try? FileManager.default.removeItem(at: stateURL)
        try? FileManager.default.removeItem(at: defaultStateURL)
        try? FileManager.default.removeItem(at: stateLocationURL)
    }
    public var snapshotsDir: URL { dotDir.appendingPathComponent("snapshots") }
    public var controlSocketURL: URL { dotDir.appendingPathComponent("control.sock") }
    public var pidURL: URL { dotDir.appendingPathComponent("host.pid") }
    public var hostLogURL: URL { dotDir.appendingPathComponent("host.log") }
    public var consoleLogURL: URL { dotDir.appendingPathComponent("console.log") }
    public var installMarkerURL: URL { dotDir.appendingPathComponent("installed") }
    public var provisionedMarkerURL: URL { dotDir.appendingPathComponent("provisioned") }

    public var exists: Bool { FileManager.default.fileExists(atPath: configURL.path) }
    public var isInstalled: Bool { FileManager.default.fileExists(atPath: installMarkerURL.path) }
    public var isProvisioned: Bool { FileManager.default.fileExists(atPath: provisionedMarkerURL.path) }

    public func loadConfig() throws -> VMConfig { try VMConfig.load(from: root) }

    /// Absolute URL of a disk, resolving its volume UUID to the drive's current mount point.
    public func resolve(_ disk: DiskSpec, drives: [Drive]) throws -> URL {
        guard let rel = disk.path else { throw VMacError(.storage, "disk has no path yet (VM not created?)") }
        guard let uuid = disk.volumeUUID else { return root.appendingPathComponent(rel) }
        guard let d = drives.first(where: { $0.volumeUUID == uuid }) else {
            throw VMacError(.storage, "drive '\(disk.drive)' isn't connected (it holds this VM's \((rel as NSString).lastPathComponent); volume \(uuid))",
                            hint: "connect it and try again; `vmac storage list` shows mounted drives")
        }
        return URL(fileURLWithPath: d.mountPath).appendingPathComponent(rel)
    }

    /// The PID of a live host process for this VM, if any.
    public var runningPID: pid_t? {
        guard let s = try? String(contentsOf: pidURL, encoding: .utf8),
              let pid = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return nil }
        guard kill(pid, 0) == 0 || errno == EPERM else { return nil }
        // A force-quit leaves the pid file behind and the pid can be reused: make sure it's still vmac.
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        let exe = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return exe.hasSuffix("/vmac") ? pid : nil
    }
}

/// ~/.vmac/registry.json: VM index used by humans' `vmac list` and `--vm <name>`.
public struct Registry: Codable, Sendable {
    public struct Entry: Codable, Sendable, Equatable {
        public var name: String
        public var path: String
        public var uuid: UUID
        public var createdAt: Date
    }
    public var vms: [Entry] = []

    public static var url: URL { Paths.vmacHome.appendingPathComponent("registry.json") }
    public static func load() -> Registry { (try? JSONFile.read(Registry.self, from: url)) ?? Registry() }
    public func save() throws { try Paths.ensureVmacHome(); try JSONFile.write(self, to: Self.url) }

    public mutating func register(_ cfg: VMConfig, at root: URL) {
        vms.removeAll { $0.uuid == cfg.uuid || $0.path == root.path }
        vms.append(.init(name: cfg.name, path: root.path, uuid: cfg.uuid, createdAt: Date()))
    }
    public mutating func unregister(path: String) { vms.removeAll { $0.path == path } }

    /// Entries whose folder still holds a VM.
    public var live: [Entry] { vms.filter { VMBundle(root: URL(fileURLWithPath: $0.path)).exists } }
}
