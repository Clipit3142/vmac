import Foundation
import Carbon

/// Rules for changing an existing VM's settings, shared by `vmac config set` and the settings window
/// (PLAN.md §12a), so a value can't be valid in one and rejected in the other.
public enum ConfigRules {
    /// Fields fixed at creation (changing them would break the VM).
    public static let createOnly = ["uuid", "macos", "user", "storage.boot.path", "storage.boot.volumeUUID", "version"]

    public static func isCreateOnly(_ key: String) -> Bool {
        createOnly.contains { key == $0 || key.hasPrefix($0 + ".") }
            || (key.hasPrefix("storage.data.") && (key.hasSuffix(".path") || key.hasSuffix(".volumeUUID")))
    }

    /// Network rules, forwards and logging reach a running `network: vmac` VM at once (`vmac net apply`).
    public static func isLiveNetwork(_ key: String) -> Bool {
        ["network.allow", "network.block", "network.forward", "network.log"].contains { key == $0 || key.hasPrefix($0 + ".") }
    }

    static func isDiskSize(_ key: String) -> Bool { key.hasPrefix("storage.") && key.hasSuffix(".size") }

    public static func guardEditable(_ key: String) throws {
        if isCreateOnly(key) { throw VMacError(.usage, "'\(key)' is fixed when the VM is created") }
        if isDiskSize(key) { throw VMacError(.usage, "'\(key)' isn't changed with `config set`", hint: "use `vmac disk grow`") }
    }

    /// When a changed setting takes effect.
    public enum Applies: String, Sendable {
        /// Used the next time vmac reads it (stop, suspend, create).
        case now
        /// Read when the VM starts: a running VM keeps its old value until it restarts.
        case nextStart
        /// Applied inside the guest by the setup script (`vmac config apply`, or a fresh create).
        case guestSetup
        /// Fixed when the VM was created.
        case create
    }

    public static func applies(_ key: String) -> Applies {
        if isCreateOnly(key) || isDiskSize(key) { return .create }
        if key.hasPrefix("region.") || key == "region" || key.hasPrefix("guest.") || key == "performance.leanGuest" { return .guestSetup }
        if ["performance.stopAction", "performance.stateDrive", "performance.warmSnapshot", "performance.profile", "name"].contains(key) { return .now }
        if isLiveNetwork(key) { return .now }
        if key.hasPrefix("storage.drive") { return .now }   // storage.drives, storage.driveMode: read when a disk is placed
        return .nextStart
    }

    /// Dotted paths of every leaf value that differs (arrays count as one value).
    public static func changedKeys(_ old: VMConfig, _ new: VMConfig) -> [String] {
        guard let a = try? object(old), let b = try? object(new) else { return [] }
        var out: [String] = []
        diff(a, b, prefix: "", into: &out)
        return out.sorted()
    }

    static func object(_ cfg: VMConfig) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(cfg)) as? [String: Any] ?? [:]
    }

    static func diff(_ a: Any?, _ b: Any?, prefix: String, into out: inout [String]) {
        if let da = a as? [String: Any], let db = b as? [String: Any] {
            for k in Set(da.keys).union(db.keys) {
                diff(da[k], db[k], prefix: prefix.isEmpty ? k : "\(prefix).\(k)", into: &out)
            }
            return
        }
        if let la = a as? [Any], let lb = b as? [Any], la.count == lb.count,
           la.allSatisfy({ $0 is [String: Any] }), lb.allSatisfy({ $0 is [String: Any] }) {
            for i in la.indices { diff(la[i], lb[i], prefix: "\(prefix).\(i)", into: &out) }
            return
        }
        if !same(a, b) { out.append(prefix) }
    }

    static func same(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case (nil, _), (_, nil): return false
        default:
            let wrap: (Any) -> Data? = { try? JSONSerialization.data(withJSONObject: ["v": $0], options: .sortedKeys) }
            return wrap(a!) == wrap(b!)
        }
    }

    public struct Check: Sendable {
        public var errors: [Caps.Violation] = []
        public var warnings: [String] = []
        public var ok: Bool { errors.isEmpty }
    }

    /// Caps for this VM: memory promised to *other* running VMs counts against it, its own doesn't.
    public static func caps(for bundle: VMBundle, current: VMConfig) -> Caps {
        let used = RunningVMs.memoryInUse()
        return Caps(memoryInUse: bundle.runningPID == nil ? used : used - current.memory)
    }

    /// Everything wrong with going from `old` to `new`.
    public static func validate(_ new: VMConfig, against old: VMConfig, caps: Caps) -> Check {
        var c = Check()
        func fail(_ resource: String, _ msg: String) { c.errors.append(.init(resource: resource, message: msg, overridable: false)) }
        for key in changedKeys(old, new) {
            if isCreateOnly(key) { fail("config", "'\(key)' is fixed when the VM is created") }
            else if isDiskSize(key) { fail("disk", "disk sizes can't be changed here yet (`vmac disk grow` comes in a later version)") }
        }
        if new.name.trimmingCharacters(in: .whitespaces).isEmpty { fail("name", "the name can't be empty") }
        let caps = caps.check(cpu: new.cpu, memory: new.memory, display: new.display, overrides: new.overrides)
        c.errors += caps.errors
        c.warnings += caps.warnings
        if new.display.width < 640 || new.display.height < 480 { fail("display", "display must be at least 640×480") }
        if new.network.mac != "auto" && !isMAC(new.network.mac) { fail("network", "'\(new.network.mac)' isn't a MAC address like 52:54:00:12:34:56") }
        if new.performance.stateDrive.trimmingCharacters(in: .whitespaces).isEmpty { fail("performance", "stateDrive can't be empty (use auto)") }
        for r in new.network.allow + new.network.block where (try? NetPolicy.parse(r)) == nil {
            fail("network", "'\(r)' isn't a rule: use an address, a CIDR, a name, or host, lan or internet")
        }
        var listening = Set<String>()
        for f in new.network.forward {
            guard let pf = try? PortForward.parse(f) else { fail("network", "'\(f)' isn't a port forward like 8080:80"); continue }
            if !listening.insert("\(pf.bind):\(pf.hostPort)").inserted { fail("network", "two forwards listen on \(pf.bind):\(pf.hostPort)") }
        }
        if new.network.mode != .vmac, new.network != old.network,
           !(new.network.allow.isEmpty && new.network.block.isEmpty && new.network.forward.isEmpty) {
            c.warnings.append("network rules and forwards only apply with network mode vmac (this VM uses \(new.network.mode.rawValue))")
        }
        var shareNames = Set<String>()
        for s in new.shares {
            if s.name.isEmpty { fail("shares", "every shared folder needs a name") }
            else if !shareNames.insert(s.name).inserted { fail("shares", "two shared folders are named '\(s.name)'") }
            if !FileManager.default.fileExists(atPath: Paths.expandTilde(s.host)) { c.warnings.append("shared folder \(s.host) doesn't exist") }
        }
        if new.storage.hasNoDrives { c.warnings.append(StorageSpec.noDrivesWarning) }
        return c
    }

    static func isMAC(_ s: String) -> Bool {
        let parts = s.split(separator: ":")
        return parts.count == 6 && parts.allSatisfy { $0.count == 2 && $0.allSatisfy(\.isHexDigit) }
    }

    /// Validates and writes `new`. Returns warnings; throws the first error.
    @discardableResult
    public static func save(_ new: VMConfig, old: VMConfig, bundle: VMBundle, caps given: Caps? = nil) throws -> [String] {
        var new = new
        new.uuid = old.uuid
        let check = validate(new, against: old, caps: given ?? caps(for: bundle, current: old))
        if let e = check.errors.first { throw e.asError }
        try new.save(to: bundle.root)
        return check.warnings
    }

    /// Notes about a change for a VM in this state (shown by `config set` and the window).
    public static func notes(changed: [String], running: Bool, suspended: Bool) -> [String] {
        var n: [String] = []
        let restart = changed.filter { applies($0) == .nextStart }
        if running && !restart.isEmpty { n.append("applies on next start: \(restart.joined(separator: ", "))") }
        if changed.contains(where: { applies($0) == .guestSetup }) {
            n.append(running ? "region and guest settings reach the guest with `vmac config apply`" : "region and guest settings reach the guest with `vmac config apply` once it runs")
        }
        if suspended && !running && !restart.isEmpty {
            n.append("the VM is suspended; if this changes its hardware (cpu, memory, display, audio, disks, shares), the saved session can't be resumed and the next start boots fresh")
        }
        return n
    }
}

/// What `vmac create` will be asked to do; turned into its command line (the settings window runs the CLI, so
/// both create VMs the same way).
public struct CreateOptions: Codable, Sendable, Equatable {
    public var name = ""
    public var parent = ""
    public var cpu: Int?
    public var memory: ByteSize?
    public var disk: ByteSize = .gib(64)
    public var display: String?            // WIDTHxHEIGHT@PPI or native; nil = profile's
    public var profile: PerfProfile = .balanced
    public var locale: String?
    public var languages: [String]?
    public var timezone: String?
    public var keyboardLayouts: [String]?
    public var units: String?
    public var hostname: String?
    public var appearance: String?
    public var automationDefaults = true
    public var network: NetworkMode = .vmac
    public var shares: [ShareSpec] = []
    public var audio: Bool?                // nil = profile's
    public var fullName: String?
    public var sudoNoPassword = false
    public var warmSnapshot = true
    public var overrides: [String] = []
    public var keepIPSW = false
    public var drives: [String]?

    public init() {}

    /// Environment variable that carries a chosen password, so it never shows in `ps`.
    public static let passwordEnv = "VMAC_CREATE_PASSWORD"

    public func arguments(dryRun: Bool = false) -> [String] {
        var a = ["create", name, "--in", parent]
        if let v = cpu { a += ["--cpu", "\(v)"] }
        if let v = memory { a += ["--memory", v.description] }
        a += ["--disk", disk.description]
        if let v = display { a += ["--display", v] }
        a += ["--profile", profile.rawValue]
        if let v = locale { a += ["--locale", v] }
        if let v = languages, !v.isEmpty { a += ["--language", v.joined(separator: ",")] }
        if let v = timezone { a += ["--timezone", v] }
        if let v = keyboardLayouts, !v.isEmpty { a += ["--keyboard-layout", v.joined(separator: ",")] }
        if let v = units { a += ["--units", v] }
        if let v = hostname, !v.isEmpty { a += ["--hostname", v] }
        if let v = appearance { a += ["--appearance", v] }
        if !automationDefaults { a.append("--no-automation-defaults") }
        if network != .vmac { a += ["--network", network.rawValue] }
        for s in shares { a += ["--share", s.host + (s.readOnly ? "" : ":rw")] }
        if audio == false { a.append("--no-audio") }
        if let v = fullName, !v.isEmpty { a += ["--full-name", v] }
        if sudoNoPassword { a.append("--sudo-nopasswd") }
        if !warmSnapshot { a.append("--no-warm-snapshot") }
        for o in overrides { a += ["--override", o] }
        if keepIPSW { a.append("--keep-ipsw") }
        if let d = drives, !d.isEmpty { a += ["--drives", d.joined(separator: ",")] }
        if dryRun { a.append("--dry-run") }
        return a
    }
}

/// Choices for the region pickers, from macOS's own lists.
public enum RegionCatalog {
    public struct Item: Hashable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public init(id: String, name: String) { self.id = id; self.name = name }
    }

    static func displayName(_ id: String) -> String {
        Locale(identifier: "en_US").localizedString(forIdentifier: id) ?? id
    }

    /// Locales such as en_US, it_IT (region formats).
    public static let locales: [Item] = Locale.availableIdentifiers
        .filter { $0.contains("_") && !$0.contains("@") }
        .map { Item(id: $0, name: displayName($0)) }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

    /// Preferred-language tags such as en-US, it, zh-Hans.
    public static let languages: [Item] = {
        var seen = Set<String>()
        var out: [Item] = []
        for raw in Locale.availableIdentifiers where !raw.contains("@") {
            let tag = raw.replacingOccurrences(of: "_", with: "-")
            guard tag.split(separator: "-").count <= 2, seen.insert(tag).inserted else { continue }
            out.append(Item(id: tag, name: displayName(raw)))
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }()

    public static let timeZones: [String] = ["auto"] + TimeZone.knownTimeZoneIdentifiers.sorted()

    /// Keyboard layout names as macOS lists them ("U.S.", "Italian", …).
    public static let keyboardLayouts: [String] = {
        TISLock.lock.lock()
        defer { TISLock.lock.unlock() }
        let filter = [kTISPropertyInputSourceType as String: kTISTypeKeyboardLayout as String] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource] else { return ["U.S."] }
        var names = Set<String>()
        for src in list {
            guard let p = TISGetInputSourceProperty(src, kTISPropertyLocalizedName) else { continue }
            names.insert(Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String)
        }
        return names.isEmpty ? ["U.S."] : names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }()

    public static let units = ["metric", "imperial"]
    public static let temperatures = ["C", "F"]
    public static let weekdays = ["monday", "sunday", "saturday"]
    public static let appearances = ["light", "dark"]
}
