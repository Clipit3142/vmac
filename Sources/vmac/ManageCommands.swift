import ArgumentParser
import Foundation
import Security
import Virtualization
import VMacCore
import VMacPrivate

// MARK: config

struct ConfigCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config", abstract: "Show or change a VM's settings.",
        subcommands: [Show.self, Keys.self, Get.self, Set.self, Edit.self, Apply.self], defaultSubcommand: Show.self)

    struct Apply: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Re-apply region and guest defaults to a running VM (the same script `create` runs), plus any pending disk steps.",
            discussion: "Use after changing region or guest settings, or to give an older VM newer automation defaults.")
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let (ssh, creds, cfg) = try guestSSH(globals)
                // Also any pending guest steps (new data disks, grown disks), so they needn't wait for a restart.
                let b = try globals.bundle()
                var tasks = GuestTasks.load(b)
                tasks.setup = true
                let r = try ssh.runAsRoot(script: tasks.script(cfg), password: creds.password)
                guard r.status == 0 else { throw VMacError(.guestUnreachable, "setup script failed: \(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))") }
                GuestTasks.clear(b)
                let lines = r.stdout.split(separator: "\n").map(String.init)
                if globals.json {
                    Output.json(["applied": lines.filter { $0.hasPrefix("ok") }.map { String($0.dropFirst(5)) },
                                 "skipped": lines.filter { $0.hasPrefix("skip") }.map { String($0.dropFirst(5)) }])
                } else {
                    lines.filter { $0 != "done" }.forEach { print($0) }
                }
            }
        }
    }

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print vmac.json.")
        @OptionGroup var globals: Globals
        func run() throws { try runSync(json: globals.json) { Output.json(try globals.bundle().loadConfig()) } }
    }

    struct KeyRow: Encodable {
        var key: String
        var value: String?
        var kind: String
        var choices: [String]?
        var applies: String
        var help: String
        var command: String?
    }

    struct Keys: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the settings `config set` takes, with their values and what they accept.",
            discussion: """
            vmac config keys                 every setting
            vmac config keys network         settings starting with network
            vmac config keys network.mode    one setting in detail
            vmac config keys --all           also those fixed at creation
            """)
        @Argument(help: "Only settings starting with this.") var filter: String?
        @Flag(help: "Include settings fixed at creation.") var all = false
        @OptionGroup var globals: Globals

        func run() throws {
            try runSync(json: globals.json) {
                let obj = try ConfigEditor.object(try globals.bundle().loadConfig())
                let f = filter.map { $0 == "profile" ? "performance.profile" : $0 }
                let exact = f.flatMap { ConfigKeys.find($0) }
                let keys = ConfigKeys.all.filter { c in
                    if let e = exact { return c.key == e.key }
                    if let f, !(c.key == f || c.key.hasPrefix(f + ".") || c.key.hasPrefix(f)) { return false }
                    return all || c.kind != .fixed || f != nil
                }
                if keys.isEmpty, let f { throw ConfigKeys.unknownKey(f) }
                let rows = keys.map { c in
                    KeyRow(key: c.key, value: Self.show(ConfigEditor.get(obj, path: c.key), key: c.key), kind: c.kind.rawValue,
                           choices: c.choices.isEmpty ? nil : c.choices, applies: Self.applies(c), help: c.help, command: c.command)
                }
                if globals.json { Output.json(rows); return }
                if let e = exact, let r = rows.first {
                    print("\(e.key) = \(r.value ?? "(unset)")")
                    print("  \(e.help)")
                    print("  accepts: \(e.valueHint)")
                    if e.kind == .list, let cmd = e.command { print("  also:    `\(cmd)`") }
                    print("  applies: \(r.applies)")
                    return
                }
                Output.table(zip(keys, rows).map { c, r in [c.key, Self.clip(r.value ?? "—"), c.valueHint, r.applies] },
                             header: ["KEY", "VALUE", "ACCEPTS", "APPLIES"])
            }
        }

        static func applies(_ c: ConfigKey) -> String {
            switch c.kind {
            case .fixed: return "fixed"
            case .managed: return "—"
            default: break
            }
            switch ConfigRules.applies(c.key) {
            case .now: return "now"
            case .nextStart: return "next start"
            case .guestSetup: return "config apply"
            case .create: return "fixed"
            }
        }

        static func show(_ v: Any?, key: String) -> String? {
            switch v {
            case nil, is NSNull: return nil
            case let s as String: return s.isEmpty ? "\"\"" : s
            case let b as Bool: return b ? "true" : "false"
            case let a as [Any]:
                if a.isEmpty { return "(none)" }
                return a.map { item -> String in
                    if let d = item as? [String: Any] { return (d["name"] ?? d["label"] ?? d["drive"]).map { "\($0)" } ?? "{…}" }
                    return "\(item)"
                }.joined(separator: ",")
            case let d as [String: Any]: return "{\(d.count) settings}"
            case let v?: return "\(v)"
            }
        }

        static func clip(_ s: String) -> String { s.count > 28 ? String(s.prefix(27)) + "…" : s }
    }

    struct Get: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print one setting, e.g. `vmac config get display.width`.")
        @Argument(help: "Dotted path, e.g. memory or display.width.") var key: String
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let obj = try ConfigEditor.object(try globals.bundle().loadConfig())
                guard let v = ConfigEditor.get(obj, path: key) else {
                    // A known setting that's unset (region.hostname) prints nothing / null.
                    if ConfigKeys.find(key) != nil { if globals.json { print("null") }; return }
                    throw ConfigKeys.unknownKey(key)
                }
                if let s = v as? String, !globals.json { print(s) } else {
                    let d = try JSONSerialization.data(withJSONObject: v, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed])
                    print(String(decoding: d, as: UTF8.self))
                }
            }
        }
    }

    struct SetReply: Encodable {
        var message: String
        var changed: [String]
        var profile: [String]?
        var warnings: [String]?
        var notes: [String]?
    }

    struct Set: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Change settings: `vmac config set cpu=4 memory=6G display.width=2560`.",
            discussion: "Changes apply on the next start. Caps are checked; use --override to lift a soft cap.")
        @Argument(help: "key=value pairs") var pairs: [String]
        @Option(help: "Lift a soft cap (cpu, memory, display).") var override: [String] = []
        @OptionGroup var globals: Globals

        func run() throws {
            try runSync(json: globals.json) {
                let b = try globals.bundle()
                var cfg = try b.loadConfig()
                for o in override { try cfg.overrides.enable(o) }
                // A profile is applied first, so other pairs in the same command can adjust it.
                var profile: PerfProfile?
                var rest: [(String, String)] = []
                for p in pairs {
                    guard let eq = p.firstIndex(of: "=") else { throw VMacError(.usage, "expected key=value, got '\(p)'") }
                    let key = String(p[..<eq])
                    let value = try ConfigKeys.check(key, String(p[p.index(after: eq)...]))
                    if key == "performance.profile" || key == "profile" {
                        guard let pr = PerfProfile(rawValue: value), pr != .custom else {
                            throw VMacError(.usage, "unknown profile '\(value)'", hint: "agent, balanced or desktop")
                        }
                        profile = pr
                    } else {
                        try ConfigEditor.guardEditable(key)
                        rest.append((key, value))
                    }
                }
                var changes: [String] = []
                if let pr = profile { changes = cfg.apply(profile: pr) }
                var obj = try ConfigEditor.object(cfg)
                for (key, value) in rest { try ConfigEditor.set(&obj, path: key, raw: value) }
                var new: VMConfig
                do { new = try JSONDecoder().decode(VMConfig.self, from: JSONSerialization.data(withJSONObject: obj)) } catch {
                    throw VMacError(.usage, ConfigKeys.describe(error))
                }
                // A key vmac doesn't know is dropped by decoding: catch typos instead of saying "saved".
                let back = try ConfigEditor.object(new)
                for (key, value) in rest where value != "null" && ConfigEditor.get(back, path: key) == nil {
                    throw ConfigKeys.unknownKey(key)
                }
                if !rest.isEmpty { new.relabelProfile() }
                new.uuid = cfg.uuid
                let warnings = try ConfigRules.save(new, old: cfg, bundle: b)
                var info: [String] = []
                if let pr = profile {
                    info.append("profile \(pr.rawValue): \(pr.summary)")
                    info += changes.map { "  \($0)" }
                } else if new.performance.profile != cfg.performance.profile {
                    info.append("profile is now \(new.performance.profile.rawValue)")
                }
                let allChanged = ConfigRules.changedKeys(cfg, new)
                var changed = allChanged
                var notes: [String] = []
                if changed.contains(where: { $0.hasPrefix("shares") }), let live = ShareSync.push(b, new.shares) {
                    if !live.hasPrefix("note:") { changed.removeAll { $0.hasPrefix("shares") } }
                    notes.append(live.hasPrefix("note: ") ? String(live.dropFirst(6)) : "shared folders: \(live)")
                }
                if changed.contains(where: ConfigRules.isLiveNetwork), let live = NetSync.push(b, new.network, running: cfg) {
                    if !live.hasPrefix("note:") { changed.removeAll(where: ConfigRules.isLiveNetwork) }
                    notes.append(live.hasPrefix("note: ") ? String(live.dropFirst(6)) : "network: \(live.replacingOccurrences(of: "\n", with: "; "))")
                }
                notes += ConfigRules.notes(changed: changed, running: b.runningPID != nil, suspended: b.hasSavedState)
                if globals.json {
                    Output.json(SetReply(message: "saved", changed: allChanged, profile: info.isEmpty ? nil : info,
                                         warnings: warnings.isEmpty ? nil : warnings, notes: notes.isEmpty ? nil : notes))
                    return
                }
                warnings.forEach { Output.err("warning: \($0)") }
                info.forEach { print($0) }
                notes.forEach { Output.err("note: \($0)") }
                print("saved")
            }
        }
    }

    struct Edit: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Open vmac.json in $EDITOR and validate it.")
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let b = try globals.bundle()
                let editor = ProcessInfo.processInfo.environment["EDITOR"] ?? "vi"
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                p.arguments = [editor, b.configURL.path]
                try p.run(); p.waitUntilExit()
                _ = try b.loadConfig()
                Output.done(globals.json, "vmac.json is valid")
            }
        }
    }
}

enum ConfigEditor {
    static func guardEditable(_ key: String) throws { try ConfigRules.guardEditable(key) }

    static func object(_ cfg: VMConfig) throws -> [String: Any] {
        let enc = JSONEncoder()
        return try JSONSerialization.jsonObject(with: enc.encode(cfg)) as! [String: Any]
    }

    static func get(_ obj: Any, path: String) -> Any? {
        var cur: Any? = obj
        for part in path.split(separator: ".") {
            if let d = cur as? [String: Any] { cur = d[String(part)] }
            else if let a = cur as? [Any], let i = Int(part), a.indices.contains(i) { cur = a[i] }
            else { return nil }
        }
        return cur
    }

    static func set(_ obj: inout [String: Any], path: String, raw: String) throws {
        let parts = path.split(separator: ".").map(String.init)
        guard get(obj, path: path) != nil || parts.count > 0 else { throw VMacError(.usage, "no setting '\(path)'") }
        guard get(obj, path: parts.dropLast().joined(separator: ".")) != nil || parts.count == 1 else {
            throw VMacError(.usage, "no setting '\(path)'")
        }
        let existing = get(obj, path: path)
        let value: Any
        if raw == "null" { value = NSNull() }   // clears an optional setting (others go back to their default)
        else if existing is [Any] && raw.isEmpty { value = [String]() }
        else if existing is Bool || raw == "true" || raw == "false" { value = (raw == "true" || raw == "yes" || raw == "on") }
        else if existing is Int || existing is Double, let n = Int(raw) { value = n }
        else if existing is [Any] { value = raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) } }
        else { value = raw }
        obj = setValue(obj, parts[...], value) as! [String: Any]
    }

    private static func setValue(_ node: Any, _ parts: ArraySlice<String>, _ value: Any) -> Any {
        guard let key = parts.first else { return value }
        var d = node as? [String: Any] ?? [:]
        d[key] = setValue(d[key] ?? [String: Any](), parts.dropFirst(), value)
        return d
    }
}

// MARK: storage

struct StorageCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "storage", abstract: "Choose which drives vmac may use and see how they rank.",
        subcommands: [ListDrives.self, Add.self, Remove.self, Default.self, Bench.self], defaultSubcommand: ListDrives.self)

    struct DriveRow: Encodable {
        var name: String, uuid: String, mount: String, kind: String, fs: String
        var free: String, usable: String, reserve: String, score: Int, inPool: Bool, isDefault: Bool, use: String
    }

    struct ListDrives: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "Show mounted drives, their speed rank and free space.")
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let pool = StoragePool.load()
                let drives = DriveScanner.scan(bench: pool.bench).sorted { $0.score > $1.score }
                let rows = drives.map { d -> DriveRow in
                    let use: String
                    switch d.eligibility() {
                    case .vmDisks: use = "VM disks" + (d.ownersEnabled ? "" : " (no ownership: VM folders elsewhere)")
                    case .cacheOnly(let why): use = "installer cache only: \(why)"
                    case .excluded(let why): use = "not usable: \(why)"
                    }
                    return DriveRow(name: d.name, uuid: d.volumeUUID, mount: d.mountPath, kind: d.kindLabel, fs: d.fileSystem,
                                    free: d.available.description, usable: d.usable.description, reserve: d.reserve.description,
                                    score: d.score, inPool: pool.contains(d), isDefault: pool.defaultVolumeUUID == d.volumeUUID, use: use)
                }
                if globals.json { Output.json(rows); return }
                Output.table(rows.map { [($0.inPool ? "●" : "○") + ($0.isDefault ? "*" : " "), $0.name, $0.kind, $0.fs, $0.free, $0.usable, "\($0.score)", $0.use] },
                             header: ["  ", "DRIVE", "KIND", "FS", "FREE", "USABLE", "RANK", "USE"])
                print("\n● in pool  ○ not in pool  * default   pool: \(pool.isAuto ? "auto (all eligible drives)" : "\(pool.members.count) selected")")
                print("usable = free − reserve (larger of 10G or 5%). `vmac storage bench` measures real speed.")
            }
        }
    }

    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Add a drive to the pool (name, UUID or mount path).")
        @Argument(help: "Drive name, volume UUID or mount path (see `vmac storage list`).") var drive: String
        @OptionGroup var opts: JSONOption
        func run() throws {
            try runSync(json: opts.json) {
                var pool = StoragePool.load()
                let drives = DriveScanner.scan(bench: pool.bench)
                guard let d = StoragePool.match(drive, in: drives) else { throw VMacError(.notFound, "no mounted drive '\(drive)'") }
                if case .excluded(let why) = d.eligibility() { throw VMacError(.storage, "\(d.name) can't be used: \(why)") }
                if pool.isAuto {
                    // Switching from auto to explicit: keep the boot drive so existing behaviour doesn't vanish.
                    if let boot = drives.first(where: { $0.mountPath == "/" }), boot.volumeUUID != d.volumeUUID {
                        pool.members.append(.init(volumeUUID: boot.volumeUUID, name: boot.name, addedAt: Date()))
                    }
                }
                if !pool.members.contains(where: { $0.volumeUUID == d.volumeUUID }) {
                    pool.members.append(.init(volumeUUID: d.volumeUUID, name: d.name, addedAt: Date()))
                }
                try pool.save()
                Output.done(opts.json, "added \(d.name) (\(d.kindLabel), \(d.usable) usable)")
            }
        }
    }

    struct Remove: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Remove a drive from the pool (existing VMs keep their disks).")
        @Argument(help: "Drive name, volume UUID or mount path (see `vmac storage list`).") var drive: String
        @OptionGroup var opts: JSONOption
        func run() throws {
            try runSync(json: opts.json) {
                var pool = StoragePool.load()
                let drives = DriveScanner.scan()
                let uuid = StoragePool.match(drive, in: drives)?.volumeUUID ?? drive
                guard pool.members.contains(where: { $0.volumeUUID == uuid || $0.name == drive }) else {
                    throw VMacError(.notFound, "'\(drive)' isn't in the pool")
                }
                pool.members.removeAll { $0.volumeUUID == uuid || $0.name == drive }
                if pool.defaultVolumeUUID == uuid { pool.defaultVolumeUUID = nil }
                try pool.save()
                Output.done(opts.json, pool.isAuto ? "removed; pool is back to auto (all eligible drives)" : "removed")
            }
        }
    }

    struct Default: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Prefer this drive when speeds are equal.")
        @Argument(help: "Drive name, volume UUID or mount path (see `vmac storage list`).") var drive: String
        @OptionGroup var opts: JSONOption
        func run() throws {
            try runSync(json: opts.json) {
                var pool = StoragePool.load()
                guard let d = StoragePool.match(drive, in: DriveScanner.scan()) else { throw VMacError(.notFound, "no mounted drive '\(drive)'") }
                pool.defaultVolumeUUID = d.volumeUUID
                try pool.save()
                Output.done(opts.json, "default drive: \(d.name)")
            }
        }
    }

    struct Bench: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Measure drive speed (writes and deletes a 1G test file).")
        @Argument(help: "Drive name (default: every writable APFS drive).") var drive: String?
        @OptionGroup var opts: JSONOption
        func run() throws {
            try runSync(json: opts.json) {
                var pool = StoragePool.load()
                let drives = DriveScanner.scan(bench: pool.bench)
                let targets = try drive.map { s in
                    guard let d = StoragePool.match(s, in: drives) else { throw VMacError(.notFound, "no mounted drive '\(s)'") }
                    return [d]
                } ?? drives.filter { $0.eligibility() == .vmDisks }
                var results: [[String: String]] = []
                for d in targets {
                    if !opts.json { print("benchmarking \(d.name)…", terminator: ""); fflush(stdout) }
                    let r = try DriveBench.run(on: d)
                    pool.bench[d.volumeUUID] = r
                    results.append(["drive": d.name, "writeMBps": String(format: "%.0f", r.seqWriteMBps), "readMBps": String(format: "%.0f", r.seqReadMBps),
                                    "randomReadIOPS": String(format: "%.0f", r.randomReadIOPS), "rank": "\(r.score)"])
                    if !opts.json {
                        print(String(format: " write %.0f MB/s, read %.0f MB/s, random read %.0f IOPS → rank %d",
                                     r.seqWriteMBps, r.seqReadMBps, r.randomReadIOPS, r.score))
                    }
                }
                try pool.save()
                if opts.json { Output.json(results) }
            }
        }
    }
}

enum DriveBench {
    static func run(on d: Drive, size: Int = 1 << 30) throws -> BenchResult {
        let dir = Paths.storageRoot(on: d)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent(".bench-\(getpid())").path
        let fd = open(path, O_CREAT | O_RDWR | O_TRUNC, 0o600)
        guard fd >= 0 else { throw VMacError(.io, "can't write to \(d.name): \(String(cString: strerror(errno)))") }
        defer { close(fd); unlink(path) }
        _ = fcntl(fd, F_NOCACHE, 1)
        let block = 8 << 20
        let buf = UnsafeMutableRawPointer.allocate(byteCount: block, alignment: 4096)
        defer { buf.deallocate() }
        arc4random_buf(buf, block)
        var t = Date(), off = 0
        while off < size { guard pwrite(fd, buf, block, off_t(off)) == block else { throw VMacError(.io, "write failed on \(d.name)") }; off += block }
        _ = fcntl(fd, F_FULLFSYNC)
        let w = Double(size) / Date().timeIntervalSince(t) / 1e6
        t = Date(); off = 0
        while off < size { _ = pread(fd, buf, block, off_t(off)); off += block }
        let r = Double(size) / Date().timeIntervalSince(t) / 1e6
        let small = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 4096)
        defer { small.deallocate() }
        t = Date(); var n = 0
        while Date().timeIntervalSince(t) < 2 {
            _ = pread(fd, small, 4096, off_t(Int(arc4random_uniform(UInt32(size / 4096))) * 4096)); n += 1
        }
        return BenchResult(seqWriteMBps: w, seqReadMBps: r, randomReadIOPS: Double(n) / Date().timeIntervalSince(t), measuredAt: Date())
    }
}

// MARK: snapshots

struct SnapshotCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "snapshot", abstract: "Instant APFS snapshots of a stopped VM.",
        subcommands: [Create.self, ListSnaps.self, Restore.self, DeleteSnap.self], defaultSubcommand: ListSnaps.self)

    struct Create: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Snapshot the stopped VM.")
        @Argument(help: "Snapshot name.") var name: String
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let b = try globals.bundle()
                try Snapshots(b).create(name, cfg: try b.loadConfig(), drives: DriveScanner.scan())
                Output.done(globals.json, "snapshot '\(name)' created")
            }
        }
    }
    struct ListSnaps: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "List snapshots.")
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let s = Snapshots(try globals.bundle()).list()
                if globals.json { Output.json(s) } else { print(s.isEmpty ? "no snapshots" : s.joined(separator: "\n")) }
            }
        }
    }
    struct Restore: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Roll the stopped VM back to a snapshot (current disk contents are lost).")
        @Argument(help: "Snapshot name.") var name: String
        @Flag(name: .long, help: "Don't ask for confirmation.") var yes = false
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let b = try globals.bundle()
                let newer = Snapshots(b).newerDisks(than: name, cfg: try b.loadConfig(), drives: DriveScanner.scan())
                let extra = newer.isEmpty ? "" : " \(newer.joined(separator: ", ")) (added after it) will be emptied."
                guard try Output.confirm("Roll back to '\(name)'? Everything changed since then is lost.\(extra)", yes: yes, json: globals.json) else { return }
                let notes = try Snapshots(b).restore(name, cfg: try b.loadConfig(), drives: DriveScanner.scan())
                Output.done(globals.json, "restored '\(name)'", notes: notes)
            }
        }
    }
    struct DeleteSnap: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete a snapshot.")
        @Argument(help: "Snapshot name.") var name: String
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let b = try globals.bundle()
                try Snapshots(b).delete(name, cfg: try b.loadConfig(), drives: DriveScanner.scan())
                Output.done(globals.json, "deleted snapshot '\(name)'")
            }
        }
    }
}

struct Reset: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Wipe the VM back to the freshly created state ('clean' snapshot).")
    @Flag(name: .long, help: "Don't ask for confirmation.") var yes = false
    @OptionGroup var globals: Globals
    func run() throws {
        try runSync(json: globals.json) {
            let b = try globals.bundle()
            let c = try b.loadConfig()
            let newer = Snapshots(b).newerDisks(than: "clean", cfg: c, drives: DriveScanner.scan())
            let extra = newer.isEmpty ? "" : " \(newer.joined(separator: ", ")) (added later) will be emptied."
            guard try Output.confirm("Reset \(c.name) to its clean state? Everything inside the VM is lost.\(extra)", yes: yes, json: globals.json) else { return }
            let notes = try Snapshots(b).restore("clean", cfg: c, drives: DriveScanner.scan())
            Output.done(globals.json, "\(c.name) reset to clean", notes: notes)
        }
    }
}

// MARK: ipsw

struct IPSWCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ipsw", abstract: "Manage cached macOS installers.",
        subcommands: [ListIPSW.self, Latest.self, Fetch.self, Prune.self], defaultSubcommand: ListIPSW.self)

    struct ListIPSW: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "Show cached installers on all drives.")
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let drives = DriveScanner.scan()
                let c = IPSW.cached(drives: drives)
                let partial = drives.compactMap { d -> String? in
                    let dir = Paths.ipswCache(on: d)
                    let parts = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".part") }
                    return parts.isEmpty ? nil : parts.map { "\($0) on \(d.name)" }.joined(separator: ", ")
                }
                if globals.json { Output.json(c.map { ["build": $0.build, "size": $0.size.description, "path": $0.url.path] }); return }
                if c.isEmpty { print("no cached installers") }
                else { Output.table(c.map { [$0.build, $0.size.description, $0.drive.name, $0.url.path] }, header: ["BUILD", "SIZE", "DRIVE", "PATH"]) }
                partial.forEach { print("in progress: \($0)") }
            }
        }
    }

    struct Latest: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show the newest macOS this Mac can run.")
        @OptionGroup var globals: Globals
        @MainActor func run() async throws {
            try await handle(json: globals.json) {
                let r = try await IPSW.latest()
                if globals.json { Output.json(["build": r.build, "version": r.version, "url": r.url.absoluteString, "size": r.size?.description ?? ""]) }
                else { print("macOS \(r.version) (\(r.build)), \(r.size?.description ?? "?"), min \(r.minCPU) CPU / \(r.minMemory)\n\(r.url.absoluteString)") }
            }
        }
    }

    struct Fetch: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Download the latest installer (resumable) to the slowest pooled drive with room.")
        @Option(help: "Drive to download to.") var drive: String?
        @OptionGroup var opts: JSONOption
        @MainActor func run() async throws {
            try await handle(json: opts.json) {
                let r = try await IPSW.latest()
                let pool = StoragePool.load()
                let drives = DriveScanner.scan(bench: pool.bench)
                if let c = IPSW.cached(drives: drives).first(where: { $0.build == r.build }) {
                    Output.done(opts.json, "already cached: \(c.url.path)", details: ["path": c.url.path, "build": r.build]); return
                }
                let target: Drive
                if let s = drive {
                    guard let d = StoragePool.match(s, in: drives) else { throw VMacError(.notFound, "no mounted drive '\(s)'") }
                    target = d
                } else if let (_, d) = IPSW.partial(build: r.build, drives: drives) {
                    target = d
                } else {
                    let need = r.size ?? .gib(26)
                    guard let d = try pool.candidates(from: drives).sorted(by: { $0.score < $1.score })
                        .first(where: { d in
                            if case .excluded = d.eligibility() { return false }
                            return d.usable >= need
                        }) else {
                        throw VMacError(.storage, "no pooled drive has \(need) usable for the installer")
                    }
                    target = d
                }
                if !opts.json { print("downloading macOS \(r.version) (\(r.build)) to \(target.name)…") }
                let u = try IPSW.download(r, to: target)
                Output.done(opts.json, "saved \(u.path)", details: ["path": u.path, "build": r.build])
            }
        }
    }

    struct Prune: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete cached installers (and partial downloads).")
        @Flag(name: .long, help: "Don't ask for confirmation.") var yes = false
        @OptionGroup var opts: JSONOption
        func run() throws {
            try runSync(json: opts.json) {
                let drives = DriveScanner.scan()
                let files = IPSW.cached(drives: drives).map(\.url) + drives.flatMap { d -> [URL] in
                    let dir = Paths.ipswCache(on: d)
                    return ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "part" }
                }
                guard !files.isEmpty else { Output.done(opts.json, "nothing to prune"); return }
                guard try Output.confirm("Delete \(files.count) installer file(s)?\n" + files.map { "  \($0.path)" }.joined(separator: "\n"),
                                         yes: yes, json: opts.json) else { return }
                files.forEach { try? FileManager.default.removeItem(at: $0) }
                Output.done(opts.json, "deleted \(files.count) file(s)")
            }
        }
    }
}

// MARK: doctor

struct Doctor: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Check this Mac, the build and storage for problems.")
    @OptionGroup var globals: JSONOption

    struct Check: Encodable { var name: String; var status: String; var detail: String }

    @MainActor func run() async throws {
        try await handle(json: globals.json) {
            var checks: [Check] = []
            func add(_ name: String, _ ok: Bool?, _ detail: String) {
                checks.append(Check(name: name, status: ok == nil ? "warn" : (ok! ? "ok" : "fail"), detail: detail))
            }
            let host = HostInfo.current()
            let v = host.osVersion
            add("macOS", v.majorVersion >= 27, "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)")
            add("chip", HostInfo.sysctlString("hw.optional.arm64") != nil || true,
                HostInfo.sysctlString("machdep.cpu.brand_string") ?? "Apple silicon")
            add("cores", true, "\(host.totalCores) (\(host.performanceCores) performance)")
            let caps = Caps(host: host, memoryInUse: RunningVMs.memoryInUse())
            add("memory", host.memory >= .gib(8) ? true : nil,
                "\(host.memory) RAM; VMs can use up to \(caps.softMaxMemory) (soft cap), \(caps.hardMaxMemory) (hard)")
            add("supported", VZVirtualMachine.isSupported, VZVirtualMachine.isSupported ? "Virtualization.framework available" : "virtualization not supported here")

            // Entitlement: the restore catalog fails without it, which is a cheap, real test.
            let entitled = Doctor.hasVirtualizationEntitlement()
            add("entitlement", entitled, entitled ? "com.apple.security.virtualization present" : "missing: build with scripts/build.sh")

            // Screen/input API (PLAN.md §10): frames come from the VM view's framebuffer (public classes plus
            // _VZFramebufferView); input needs the hidden keyboard/pointer classes.
            let missing = VMPrivate.missingClasses()
            add("screen/input API", missing.isEmpty ? true : false,
                missing.isEmpty ? "hidden keyboard, pointer and framebuffer classes present"
                                : "missing on this macOS: \(missing.joined(separator: ", ")) (vmac screen/input won't work)")

            let pool = StoragePool.load()
            let drives = DriveScanner.scan(bench: pool.bench)
            let usable = (try? pool.candidates(from: drives))?.filter { $0.eligibility() == .vmDisks } ?? []
            let boot = usable.first { $0.usable >= Placer.minBootSize }
            let poolDesc = "pool \(pool.isAuto ? "auto" : "\(pool.members.count) drives")"
            if let b = boot {
                let faster = usable.first.map { $0.volumeUUID != b.volumeUUID ? "; faster \($0.name) has only \($0.usable) usable" : "" } ?? ""
                add("storage", true, "new boot disks go on \(b.name) (\(b.kindLabel)), \(b.usable) usable\(faster); \(poolDesc)")
            } else {
                add("storage", false, usable.isEmpty ? "no drive can hold VM disks"
                    : "no drive has \(Placer.minBootSize) usable for a boot disk (\(usable.map { "\($0.name) \($0.usable)" }.joined(separator: ", "))); \(poolDesc)")
            }
            let cached = IPSW.cached(drives: drives)
            add("installer", cached.isEmpty ? nil : true, cached.isEmpty ? "none cached (vmac create downloads ~26G)" : cached.map { "\($0.build) on \($0.drive.name)" }.joined(separator: ", "))
            let running = RunningVMs.count()
            add("running VMs", running < Caps.maxRunningVMs ? true : nil, "\(running) of \(Caps.maxRunningVMs) allowed")
            add("networking", true, "new VMs use vmac's router: internet yes, this Mac and the LAN only if allowed (`vmac net`); network nat lets a guest reach both")

            if globals.json { Output.json(checks); return }
            for c in checks {
                let icon = c.status == "ok" ? "✓" : c.status == "warn" ? "!" : "✗"
                print("\(icon) \(c.name.padding(toLength: 18, withPad: " ", startingAt: 0)) \(c.detail)")
            }
            if checks.contains(where: { $0.status == "fail" }) { throw ExitCode(1) }
        }
    }

    static func hasVirtualizationEntitlement() -> Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              let v = SecTaskCopyValueForEntitlement(task, "com.apple.security.virtualization" as CFString, nil) else { return false }
        return (v as? Bool) == true
    }
}
