import Foundation

// vmac.json: the human-editable VM configuration (PLAN.md §3.3).
// Every field has a default, so a hand-trimmed file still loads.

public struct VMConfig: Codable, Sendable, Equatable {
    public static let fileName = "vmac.json"
    public static let currentVersion = 1

    public var version: Int = VMConfig.currentVersion
    public var name: String
    public var uuid: UUID = UUID()
    public var macos: MacOSSpec = .init()
    public var cpu: Int = 4
    public var memory: ByteSize = .gib(4)
    public var storage: StorageSpec = .init()
    public var display: DisplaySpec = .init()
    public var graphics: GraphicsMode = .metal
    public var network: NetworkSpec = .init()
    public var audio: AudioSpec = .init()
    public var keyboard: KeyboardKind = .mac
    public var pointer: [PointerKind] = [.trackpad, .absolute]
    public var shares: [ShareSpec] = []
    public var clipboard: ClipboardMode = .off
    public var user: UserSpec = .init()
    public var region: RegionSpec = .init()
    public var guest: GuestSpec = .init()
    public var window: WindowSpec = .init()
    public var performance: PerformanceSpec = .init()
    public var overrides: Overrides = .init()

    public init(name: String) { self.name = name }

    enum CodingKeys: String, CodingKey {
        case version, name, uuid, macos, cpu, memory, storage, display, graphics, network, audio,
             keyboard, pointer, shares, clipboard, user, region, guest, window, performance, overrides
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        var d = VMConfig(name: name)
        d.version = try c.decodeIfPresent(Int.self, forKey: .version) ?? d.version
        d.uuid = try c.decodeIfPresent(UUID.self, forKey: .uuid) ?? d.uuid
        d.macos = try c.decodeIfPresent(MacOSSpec.self, forKey: .macos) ?? d.macos
        d.cpu = try c.decodeIfPresent(Int.self, forKey: .cpu) ?? d.cpu
        d.memory = try c.decodeIfPresent(ByteSize.self, forKey: .memory) ?? d.memory
        d.storage = try c.decodeIfPresent(StorageSpec.self, forKey: .storage) ?? d.storage
        d.display = try c.decodeIfPresent(DisplaySpec.self, forKey: .display) ?? d.display
        d.graphics = try c.decodeIfPresent(GraphicsMode.self, forKey: .graphics) ?? d.graphics
        d.network = try c.decodeIfPresent(NetworkSpec.self, forKey: .network) ?? d.network
        d.audio = try c.decodeIfPresent(AudioSpec.self, forKey: .audio) ?? d.audio
        d.keyboard = try c.decodeIfPresent(KeyboardKind.self, forKey: .keyboard) ?? d.keyboard
        d.pointer = try c.decodeIfPresent([PointerKind].self, forKey: .pointer) ?? d.pointer
        d.shares = try c.decodeIfPresent([ShareSpec].self, forKey: .shares) ?? d.shares
        d.clipboard = try c.decodeIfPresent(ClipboardMode.self, forKey: .clipboard) ?? d.clipboard
        d.user = try c.decodeIfPresent(UserSpec.self, forKey: .user) ?? d.user
        d.region = try c.decodeIfPresent(RegionSpec.self, forKey: .region) ?? d.region
        d.guest = try c.decodeIfPresent(GuestSpec.self, forKey: .guest) ?? d.guest
        d.window = try c.decodeIfPresent(WindowSpec.self, forKey: .window) ?? d.window
        d.performance = try c.decodeIfPresent(PerformanceSpec.self, forKey: .performance) ?? d.performance
        d.overrides = try c.decodeIfPresent(Overrides.self, forKey: .overrides) ?? d.overrides
        self = d
    }

    public static func load(from dir: URL) throws -> VMConfig {
        let url = dir.appendingPathComponent(fileName)
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            throw VMacError(.notFound, "no \(fileName) in \(dir.path)")
        }
        do { return try JSONDecoder().decode(VMConfig.self, from: data) } catch {
            throw VMacError(.usage, "invalid \(url.path): \(Self.describe(error))")
        }
    }

    public func save(to dir: URL) throws {
        try JSONFile.write(self, to: dir.appendingPathComponent(Self.fileName))
    }

    static func describe(_ error: Error) -> String {
        if case let DecodingError.dataCorrupted(ctx) = error { return ctx.debugDescription }
        if case let DecodingError.typeMismatch(_, ctx) = error {
            return "\(ctx.codingPath.map(\.stringValue).joined(separator: ".")): \(ctx.debugDescription)"
        }
        if case let DecodingError.keyNotFound(key, _) = error { return "missing key '\(key.stringValue)'" }
        return "\(error)"
    }
}

public struct MacOSSpec: Codable, Sendable, Equatable {
    public var build: String?
    public var version: String?
    public init() {}
}

public struct DiskSpec: Codable, Sendable, Equatable {
    /// Maximum size of the sparse image (it only uses real space as the guest writes).
    public var size: ByteSize
    /// Drive selector used at creation: "auto", a volume name, or a volume UUID.
    public var drive: String = "auto"
    /// Volume UUID the image actually lives on (set when created; survives renames).
    public var volumeUUID: String?
    /// Image path relative to that volume's root, or relative to the VM folder when on the same drive.
    public var path: String?
    /// Guest volume label (data disks only).
    public var label: String?
    public var readOnly: Bool = false

    public init(size: ByteSize, drive: String = "auto", label: String? = nil) {
        self.size = size; self.drive = drive; self.label = label
    }

    /// Points this disk at `fileName` on `drive`: inside the VM folder (.vmac/) when that's the VM folder's
    /// drive, else in that drive's vmac storage folder, found by volume UUID.
    public mutating func place(on drive: Drive, home: Drive, vmUUID: UUID, fileName: String) {
        self.drive = drive.name
        if drive.volumeUUID == home.volumeUUID {
            volumeUUID = nil
            path = ".vmac/\(fileName)"
        } else {
            let abs = Paths.storageRoot(on: drive).appendingPathComponent(vmUUID.uuidString).appendingPathComponent(fileName).path
            let mount = drive.mountPath == "/" ? "" : drive.mountPath
            volumeUUID = drive.volumeUUID
            path = String(abs.dropFirst(mount.count + 1))
        }
    }

    enum CodingKeys: String, CodingKey { case size, drive, volumeUUID, path, label, readOnly }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        size = try c.decode(ByteSize.self, forKey: .size)
        drive = try c.decodeIfPresent(String.self, forKey: .drive) ?? "auto"
        volumeUUID = try c.decodeIfPresent(String.self, forKey: .volumeUUID)
        path = try c.decodeIfPresent(String.self, forKey: .path)
        label = try c.decodeIfPresent(String.self, forKey: .label)
        readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
    }
}

public enum DiskSyncMode: String, Codable, Sendable { case full, fsync, none }
public enum DiskCachingMode: String, Codable, Sendable { case auto, cached, uncached }

public struct StorageSpec: Codable, Sendable, Equatable {
    public var boot: DiskSpec = .init(size: .gib(64))
    public var data: [DiskSpec] = []
    public var sync: DiskSyncMode = .full
    public var caching: DiskCachingMode = .auto
    /// Drives for new disks (create overflow, `disk add`), highest priority first. Any mounted drive may be
    /// listed; drives that aren't connected are skipped. Used when `driveMode` is custom or the list isn't empty.
    public var drives: [DriveRef] = []
    /// auto: the storage pool, fastest first. custom: exactly `drives`, which may be empty: then the VM has
    /// no drives and won't start until one is added.
    public var driveMode: DriveMode = .auto
    public init() {}

    public enum DriveMode: String, Codable, Sendable { case auto, custom }

    /// The VM uses its own list (possibly empty) rather than the pool.
    public var customDrives: Bool {
        get { driveMode == .custom || !drives.isEmpty }
        set { driveMode = newValue ? .custom : .auto; if !newValue { drives = [] } }
    }

    /// Every drive was removed: the VM won't start until one is added.
    public var hasNoDrives: Bool { driveMode == .custom && drives.isEmpty }

    public static let noDrivesWarning = "no drives selected: the VM won't start, and can't get new disks, until you add one"

    /// Throws when the VM has no drives (it isn't allowed to boot then).
    public func requireDrives(_ name: String) throws {
        guard hasNoDrives else { return }
        throw VMacError(.storage, "\(name) has no drives selected, so it won't start",
                        hint: "add one with `vmac disk drives add <drive>` (or Hardware › Storage in the app), or go back to automatic with `vmac disk drives auto`")
    }

    enum CodingKeys: String, CodingKey { case boot, data, sync, caching, drives, driveMode }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        boot = try c.decodeIfPresent(DiskSpec.self, forKey: .boot) ?? .init(size: .gib(64))
        data = try c.decodeIfPresent([DiskSpec].self, forKey: .data) ?? []
        sync = try c.decodeIfPresent(DiskSyncMode.self, forKey: .sync) ?? .full
        caching = try c.decodeIfPresent(DiskCachingMode.self, forKey: .caching) ?? .auto
        drives = try c.decodeIfPresent([DriveRef].self, forKey: .drives) ?? []
        driveMode = try c.decodeIfPresent(DriveMode.self, forKey: .driveMode) ?? (drives.isEmpty ? .auto : .custom)
    }


    public var totalSize: ByteSize { data.reduce(boot.size) { $0 + $1.size } }
}

public struct DisplaySpec: Codable, Sendable, Equatable {
    public var width: Int = 1920
    public var height: Int = 1200
    public var ppi: Int = 144
    public var autoResize: Bool = true
    public init() {}

    enum CodingKeys: String, CodingKey { case width, height, ppi, autoResize }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? 1920
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? 1200
        ppi = try c.decodeIfPresent(Int.self, forKey: .ppi) ?? 144
        autoResize = try c.decodeIfPresent(Bool.self, forKey: .autoResize) ?? true
    }
}

public enum GraphicsMode: String, Codable, Sendable, CaseIterable { case metal, none }

public enum NetworkMode: String, Codable, Sendable, CaseIterable {
    /// vmac's own router in the host process (PLAN.md §7): internet yes, this Mac and the LAN no, by rules.
    case vmac
    /// Apple's NAT: the guest can reach this Mac's services and the LAN.
    case nat
    case none
    /// Requires the restricted com.apple.vm.networking entitlement; refused otherwise.
    case bridged
}

public struct NetworkSpec: Codable, Sendable, Equatable {
    public var mode: NetworkMode = .vmac
    /// "auto" or a MAC address like 52:54:00:12:34:56. Set to a concrete value at creation.
    public var mac: String = "auto"
    public var bridgeInterface: String?
    /// Rules for `mode: vmac` (see NetPolicy): addresses, CIDRs, names, or host / lan / internet.
    public var allow: [String] = []
    public var block: [String] = []
    /// Port forwards for `mode: vmac` (see PortForward), e.g. "8080:80".
    public var forward: [String] = []
    /// Keep a traffic log in .vmac/net.log (`mode: vmac`).
    public var log: Bool = true
    public init() {}

    enum CodingKeys: String, CodingKey { case mode, mac, bridgeInterface, allow, block, forward, log }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(NetworkMode.self, forKey: .mode) ?? .vmac   // vmac always writes it; existing VMs keep theirs
        mac = try c.decodeIfPresent(String.self, forKey: .mac) ?? "auto"
        bridgeInterface = try c.decodeIfPresent(String.self, forKey: .bridgeInterface)
        allow = try c.decodeIfPresent([String].self, forKey: .allow) ?? []
        block = try c.decodeIfPresent([String].self, forKey: .block) ?? []
        forward = try c.decodeIfPresent([String].self, forKey: .forward) ?? []
        log = try c.decodeIfPresent(Bool.self, forKey: .log) ?? true
    }
}

public struct AudioSpec: Codable, Sendable, Equatable {
    public var output: Bool = true
    public var input: Bool = false
    public init() {}

    enum CodingKeys: String, CodingKey { case output, input }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        output = try c.decodeIfPresent(Bool.self, forKey: .output) ?? true
        input = try c.decodeIfPresent(Bool.self, forKey: .input) ?? false
    }
}

public enum KeyboardKind: String, Codable, Sendable { case mac, usb }
public enum PointerKind: String, Codable, Sendable { case trackpad, absolute }
public enum ClipboardMode: String, Codable, Sendable { case off, hostToGuest = "host-to-guest", both }

public struct ShareSpec: Codable, Sendable, Equatable {
    public var host: String
    public var name: String
    public var readOnly: Bool = true
    public init(host: String, name: String, readOnly: Bool = true) {
        self.host = host; self.name = name; self.readOnly = readOnly
    }
}

public struct UserSpec: Codable, Sendable, Equatable {
    public var username: String = "admin"
    public var fullName: String = "Admin"
    public var autoLogin: Bool = true
    public var ssh: Bool = true
    public var sudoNoPassword: Bool = false
    public init() {}

    enum CodingKeys: String, CodingKey { case username, fullName, autoLogin, ssh, sudoNoPassword }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? "admin"
        fullName = try c.decodeIfPresent(String.self, forKey: .fullName) ?? "Admin"
        autoLogin = try c.decodeIfPresent(Bool.self, forKey: .autoLogin) ?? true
        ssh = try c.decodeIfPresent(Bool.self, forKey: .ssh) ?? true
        sudoNoPassword = try c.decodeIfPresent(Bool.self, forKey: .sudoNoPassword) ?? false
    }
}

public struct RegionSpec: Codable, Sendable, Equatable {
    public var locale: String = "en_US"
    public var languages: [String] = ["en-US"]
    public var timezone: String = "auto"
    public var keyboardLayouts: [String] = ["U.S."]
    public var units: String = "metric"
    public var temperature: String = "C"
    public var clock24h: Bool = true
    public var firstWeekday: String = "monday"
    public var hostname: String?
    public init() {}

    enum CodingKeys: String, CodingKey {
        case locale, languages, timezone, keyboardLayouts, units, temperature, clock24h, firstWeekday, hostname
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var d = RegionSpec()
        d.locale = try c.decodeIfPresent(String.self, forKey: .locale) ?? d.locale
        d.languages = try c.decodeIfPresent([String].self, forKey: .languages) ?? d.languages
        d.timezone = try c.decodeIfPresent(String.self, forKey: .timezone) ?? d.timezone
        d.keyboardLayouts = try c.decodeIfPresent([String].self, forKey: .keyboardLayouts) ?? d.keyboardLayouts
        d.units = try c.decodeIfPresent(String.self, forKey: .units) ?? d.units
        d.temperature = try c.decodeIfPresent(String.self, forKey: .temperature) ?? d.temperature
        d.clock24h = try c.decodeIfPresent(Bool.self, forKey: .clock24h) ?? d.clock24h
        d.firstWeekday = try c.decodeIfPresent(String.self, forKey: .firstWeekday) ?? d.firstWeekday
        d.hostname = try c.decodeIfPresent(String.self, forKey: .hostname)
        self = d
    }
}

public struct GuestSpec: Codable, Sendable, Equatable {
    public var appearance: String = "light"
    public var automationDefaults: Bool = true
    public init() {}

    enum CodingKeys: String, CodingKey { case appearance, automationDefaults }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        appearance = try c.decodeIfPresent(String.self, forKey: .appearance) ?? "light"
        automationDefaults = try c.decodeIfPresent(Bool.self, forKey: .automationDefaults) ?? true
    }
}

public enum WindowMode: String, Codable, Sendable, CaseIterable { case headless, window, fullscreen }
/// Who may send keyboard/mouse input to a running VM (PLAN.md §6, §9).
public enum InputMode: String, Codable, Sendable, CaseIterable {
    /// You (through the window) and agents (through the API) both can.
    case shared
    /// Only agents: the window is view-only for you, so you can watch without bumping anything.
    case api
    /// Only you: API input calls are refused (423 Locked); agents can still see the screen.
    case user

    public var userInputAllowed: Bool { self != .api }
    public var apiInputAllowed: Bool { self != .user }

    public var label: String {
        switch self {
        case .shared: "shared"
        case .api: "view only (agent has control)"
        case .user: "agent locked out"
        }
    }
}

public struct WindowSpec: Codable, Sendable, Equatable {
    public var `default`: WindowMode = .headless
    public var captureSystemKeys: Bool = false
    public var inputMode: InputMode = .shared
    /// Which host screen the window opens on: "main", "external", a number from `vmac view --list-screens`,
    /// or part of the monitor's name. Empty/absent = the main screen.
    public var screen: String = ""
    public init() {}

    enum CodingKeys: String, CodingKey { case `default`, captureSystemKeys, inputMode, screen }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        `default` = try c.decodeIfPresent(WindowMode.self, forKey: .default) ?? .headless
        captureSystemKeys = try c.decodeIfPresent(Bool.self, forKey: .captureSystemKeys) ?? false
        inputMode = try c.decodeIfPresent(InputMode.self, forKey: .inputMode) ?? .shared
        screen = try c.decodeIfPresent(String.self, forKey: .screen) ?? ""
    }
}

/// Caps that the user has explicitly lifted (PLAN.md §5).
public struct Overrides: Codable, Sendable, Equatable {
    public var cpu: Bool = false
    public var memory: Bool = false
    public var disk: Bool = false
    public var display: Bool = false
    public var nonApfsDisks: Bool = false
    public init() {}

    public static let keys = ["cpu", "memory", "disk", "display", "non-apfs-disks"]

    public mutating func enable(_ key: String) throws {
        switch key.lowercased() {
        case "cpu": cpu = true
        case "memory", "ram": memory = true
        case "disk", "storage": disk = true
        case "display", "resolution": display = true
        case "non-apfs-disks", "nonapfsdisks": nonApfsDisks = true
        default:
            throw VMacError(.usage, "unknown override '\(key)'", hint: "valid: \(Self.keys.joined(separator: ", "))")
        }
    }

    public var enabled: [String] {
        var r: [String] = []
        if cpu { r.append("cpu") }
        if memory { r.append("memory") }
        if disk { r.append("disk") }
        if display { r.append("display") }
        if nonApfsDisks { r.append("non-apfs-disks") }
        return r
    }

    enum CodingKeys: String, CodingKey { case cpu, memory, disk, display, nonApfsDisks }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cpu = try c.decodeIfPresent(Bool.self, forKey: .cpu) ?? false
        memory = try c.decodeIfPresent(Bool.self, forKey: .memory) ?? false
        disk = try c.decodeIfPresent(Bool.self, forKey: .disk) ?? false
        display = try c.decodeIfPresent(Bool.self, forKey: .display) ?? false
        nonApfsDisks = try c.decodeIfPresent(Bool.self, forKey: .nonApfsDisks) ?? false
    }
}

/// Pretty, stable JSON writing with atomic replace.
public enum JSONFile {
    public static func write<T: Encodable>(_ value: T, to url: URL, permissions: Int? = nil) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try enc.encode(value)
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
        if let p = permissions {
            try FileManager.default.setAttributes([.posixPermissions: p], ofItemAtPath: url.path)
        }
    }

    public static func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }
}
