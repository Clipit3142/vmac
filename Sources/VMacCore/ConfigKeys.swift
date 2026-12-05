import Foundation

/// One setting in vmac.json, as `vmac config keys` lists it and `vmac config set` checks it.
public struct ConfigKey: Sendable, Encodable {
    public enum Kind: String, Sendable, Encodable {
        case number, bool, size, text, list
        /// One of `choices`.
        case choice
        /// A list whose items are each one of `choices`.
        case choiceList
        /// Changed by another command (`command`), not `config set`.
        case managed
        /// Fixed when the VM was created.
        case fixed
    }

    public let key: String
    public let kind: Kind
    public let choices: [String]
    public let help: String
    /// For a managed key: the command that changes it.
    public let command: String?

    init(_ key: String, _ kind: Kind, _ help: String, choices: [String] = [], command: String? = nil) {
        self.key = key; self.kind = kind; self.help = help; self.choices = choices; self.command = command
    }

    /// What values look like, for listings: "vmac | nat | none", "number", "size, e.g. 6G".
    public var valueHint: String {
        switch kind {
        case .choice: choices.joined(separator: " | ")
        case .choiceList: "list of " + choices.joined(separator: ", ")
        case .number: "number"
        case .bool: "true | false"
        case .size: "size, e.g. 6G"
        case .text: "text"
        case .list: "comma-separated list"
        case .managed: command.map { "use `\($0)`" } ?? "managed"
        case .fixed: "fixed"
        }
    }
}

/// Every setting `vmac config` knows, with what it accepts. A test keeps this in step with VMConfig.
public enum ConfigKeys {
    static func names<E: RawRepresentable & CaseIterable>(_: E.Type) -> [String] where E.RawValue == String {
        E.allCases.map(\.rawValue)
    }

    public static let all: [ConfigKey] = [
        .init("name", .text, "The VM's display name."),
        .init("cpu", .number, "CPU cores."),
        .init("memory", .size, "Memory, e.g. 4G or 6144M."),
        .init("graphics", .choice, "Metal GPU, or none.", choices: names(GraphicsMode.self)),
        .init("keyboard", .choice, "Mac keyboard (globe key and shortcuts) or a plain USB one.", choices: ["mac", "usb"]),
        .init("pointer", .choiceList, "Pointing devices; agents need absolute.", choices: ["trackpad", "absolute"]),
        .init("clipboard", .choice, "Clipboard sharing.", choices: ["off", "host-to-guest", "both"]),

        .init("display.width", .number, "Display width in pixels."),
        .init("display.height", .number, "Display height in pixels."),
        .init("display.ppi", .number, "Pixels per inch; 144 or more is Retina."),
        .init("display.autoResize", .bool, "Resize the guest display to fit the window."),

        .init("storage.sync", .choice, "How writes reach the drive: full is safest, none is fastest.", choices: ["full", "fsync", "none"]),
        .init("storage.caching", .choice, "Host caching of disk images.", choices: ["auto", "cached", "uncached"]),
        .init("storage.driveMode", .managed, "Automatic (the storage pool) or your own drive order.", command: "vmac disk drives"),
        .init("storage.drives", .managed, "Drives new disks go on, in order.", command: "vmac disk drives"),
        .init("storage.data", .managed, "Data disks.", command: "vmac disk add | remove"),
        .init("storage.boot.size", .managed, "Boot disk size.", command: "vmac disk grow"),
        .init("storage.boot.drive", .managed, "Drive the boot disk is on.", command: "vmac disk move"),
        .init("storage.boot.readOnly", .managed, "Boot disk read-only.", command: "vmac config edit"),
        .init("storage.boot.label", .managed, "Boot disk label.", command: "vmac config edit"),

        .init("network.mode", .choice, "vmac router (internet only, by rules), Apple NAT (also this Mac and the LAN), none, or bridged (needs an entitlement).",
              choices: names(NetworkMode.self)),
        .init("network.allow", .list, "Router rules: addresses, CIDRs, names, host, lan.", command: "vmac net allow"),
        .init("network.block", .list, "Router rules: addresses, CIDRs, names, internet.", command: "vmac net block"),
        .init("network.forward", .list, "Port forwards, [BIND:]HOSTPORT:GUESTPORT.", command: "vmac net forward"),
        .init("network.log", .bool, "Keep the router's traffic log."),
        .init("network.mac", .text, "MAC address, or auto."),
        .init("network.bridgeInterface", .text, "Host interface for bridged mode, e.g. en0."),

        .init("audio.output", .bool, "Speakers."),
        .init("audio.input", .bool, "Microphone."),

        .init("shares", .managed, "Shared folders.", command: "vmac share add | set | remove"),

        .init("region.locale", .text, "Locale, e.g. en_US or it_IT."),
        .init("region.languages", .list, "Preferred languages in order, e.g. en-US,it-IT."),
        .init("region.timezone", .text, "Time zone, e.g. Europe/Rome, or auto (this Mac's)."),
        .init("region.keyboardLayouts", .list, "Keyboard layouts, e.g. U.S.,Italian."),
        .init("region.units", .choice, "Measurement units.", choices: ["metric", "imperial"]),
        .init("region.temperature", .choice, "Temperature unit.", choices: ["C", "F"]),
        .init("region.clock24h", .bool, "24-hour clock."),
        .init("region.firstWeekday", .choice, "First day of the week.",
              choices: ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]),
        .init("region.hostname", .text, "Computer name in the guest (null for the default)."),

        .init("guest.appearance", .choice, "Light or dark mode.", choices: ["light", "dark"]),
        .init("guest.automationDefaults", .bool, "Guest settings that keep automation reliable (no sleep, no screen lock, …)."),

        .init("window.default", .choice, "How `vmac start` opens the VM.", choices: names(WindowMode.self)),
        .init("window.captureSystemKeys", .bool, "Send system shortcuts (⌘Tab, ⌘Space) to the guest."),
        .init("window.inputMode", .choice, "Who may control the VM: shared, api (view only for you) or user (agents locked out).",
              choices: names(InputMode.self)),
        .init("window.screen", .text, "Screen for windows and fullscreen, by name (empty for the main one)."),

        .init("performance.profile", .choice, "Apply a profile (sets several settings).", choices: ["agent", "balanced", "desktop"]),
        .init("performance.stopAction", .choice, "What `vmac stop` does.", choices: names(StopAction.self)),
        .init("performance.headlessFrames", .choice, "Screen capture without a window: always ready, or on demand (auto).",
              choices: names(HeadlessFrames.self)),
        .init("performance.stateDrive", .text, "Drive for the suspended session, by name, or auto."),
        .init("performance.warmSnapshot", .bool, "Keep a booted snapshot for faster resets."),
        .init("performance.leanGuest", .bool, "Turn off guest services agents don't need (Spotlight, Siri, …)."),

        .init("overrides.cpu", .bool, "Allow more CPU cores than the maximum (or pass --override cpu)."),
        .init("overrides.memory", .bool, "Allow more memory than the maximum."),
        .init("overrides.display", .bool, "Allow a display larger than the maximum."),
        .init("overrides.disk", .bool, "Allow disks larger than the drive's free space."),
        .init("overrides.nonApfsDisks", .bool, "Allow disks on drives that aren't APFS."),

        .init("user.username", .fixed, "Guest account name."),
        .init("user.fullName", .fixed, "Guest account full name."),
        .init("user.autoLogin", .fixed, "Automatic login."),
        .init("user.ssh", .fixed, "Remote Login (SSH)."),
        .init("user.sudoNoPassword", .fixed, "Passwordless sudo."),
        .init("macos.version", .fixed, "Installed macOS version."),
        .init("macos.build", .fixed, "Installed macOS build."),
        .init("uuid", .fixed, "The VM's identity."),
        .init("version", .fixed, "vmac.json format version."),
        .init("storage.boot.path", .fixed, "Boot disk image."),
        .init("storage.boot.volumeUUID", .fixed, "Volume the boot disk is on."),
    ]

    public static func find(_ key: String) -> ConfigKey? {
        all.first { $0.key == key } ?? (key == "profile" ? find("performance.profile") : nil)
    }

    /// Keys below `key` itself or below a list in the catalog (`storage.data.0.label`), which `set` reaches by path.
    static func isBelowKnown(_ key: String) -> Bool {
        all.contains { key.hasPrefix($0.key + ".") }
    }

    /// Keys a mistyped `key` probably meant: same last part, a containing key, or a near spelling.
    public static func suggestions(for key: String) -> [String] {
        let k = key.lowercased()
        let last = k.split(separator: ".").last.map(String.init) ?? k
        var scored: [(String, Int)] = []
        for c in all where c.kind != .fixed {
            let ck = c.key.lowercased()
            let cLast = ck.split(separator: ".").last.map(String.init) ?? ck
            if cLast == last || ck.hasPrefix(k + ".") { scored.append((c.key, 0)); continue }
            let d = min(distance(k, ck), distance(last, cLast) + 1)
            if d <= max(2, last.count / 4) { scored.append((c.key, d)) }
        }
        return scored.sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0 < $1.0 }.prefix(3).map(\.0)
    }

    public static func unknownKey(_ key: String) -> VMacError {
        let s = suggestions(for: key)
        let hint = (s.isEmpty ? "" : "did you mean \(s.joined(separator: ", "))? ") + "`vmac config keys` lists them"
        return VMacError(.usage, "no setting '\(key)'", hint: hint)
    }

    /// Checks `raw` against what `key` accepts, before it goes into vmac.json, and returns it normalized
    /// ("Dark" → "dark", "on" → "true"). Unknown keys and keys owned by other commands are refused.
    public static func check(_ key: String, _ raw: String) throws -> String {
        guard let c = find(key) else {
            if isBelowKnown(key) { return raw }
            throw unknownKey(key)
        }
        if raw == "null" { return raw }
        func bad(_ what: String) -> VMacError { VMacError(.usage, "\(c.key) must be \(what), not '\(raw)'") }
        switch c.kind {
        case .fixed:
            throw VMacError(.usage, "'\(c.key)' is fixed when the VM is created")
        case .managed:
            throw VMacError(.usage, "'\(c.key)' isn't changed with `config set`", hint: c.command.map { "use `\($0)`" })
        case .number:
            guard Int(raw) != nil else { throw bad("a whole number") }
        case .size:
            guard ByteSize(parsing: raw) != nil else { throw bad("a size like 4G or 6144M") }
        case .bool:
            switch raw.lowercased() {
            case "true", "yes", "on", "1": return "true"
            case "false", "no", "off", "0": return "false"
            default: throw bad("true or false")
            }
        case .choice:
            guard let m = c.choices.first(where: { $0.caseInsensitiveCompare(raw) == .orderedSame }) else {
                throw bad(oneOf(c.choices))
            }
            return m
        case .choiceList:
            let items = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            var out: [String] = []
            for i in items {
                guard let m = c.choices.first(where: { $0.caseInsensitiveCompare(i) == .orderedSame }) else {
                    throw VMacError(.usage, "\(c.key) takes \(oneOf(c.choices)), not '\(i)'")
                }
                out.append(m)
            }
            return out.joined(separator: ",")
        case .text, .list:
            break
        }
        return raw
    }

    static func oneOf(_ choices: [String]) -> String {
        choices.count == 2 ? "\(choices[0]) or \(choices[1])"
            : "one of " + choices.dropLast().joined(separator: ", ") + " or " + choices.last!
    }

    /// A decoding error as a sentence about the setting it hit, for values `check` let through.
    public static func describe(_ error: Error) -> String {
        let ctx: DecodingError.Context?
        switch error as? DecodingError {
        case .dataCorrupted(let c)?, .typeMismatch(_, let c)?, .valueNotFound(_, let c)?: ctx = c
        default: ctx = nil
        }
        guard let ctx else { return VMConfig.describe(error) }
        let path = ctx.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
        if let c = find(path), !c.choices.isEmpty { return "\(path) must be \(oneOf(c.choices))" }
        return path.isEmpty ? ctx.debugDescription : "\(path): \(ctx.debugDescription)"
    }

    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty || b.isEmpty { return max(a.count, b.count) }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }
}
