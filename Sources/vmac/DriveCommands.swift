import ArgumentParser
import Foundation
import VMacCore

/// `vmac disk drives`: which drives a VM puts new disks on, highest priority first (`storage.drives`).
struct DrivesCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "drives",
        abstract: "Choose and rank the drives a VM puts new disks on.",
        discussion: """
        New disks go on the first drive in the list with room; when it's full, the next one is used. That covers
        the boot disk and overflow at `vmac create`, and `vmac disk add`. Existing disks stay where they are
        (`vmac disk move` moves them). Any mounted APFS drive can be listed, not only pooled ones; a drive that
        isn't connected is skipped. With no list the VM uses the storage pool, fastest first ("automatic").
        Removing every drive is allowed, but the VM won't start (and can't get new disks) until one is added.
          vmac disk drives                         # the VM's drives in order (--all adds the others)
          vmac disk drives set ed256gb internal    # use these, in this order
          vmac disk drives add T7 --at 1           # put T7 first
          vmac disk drives move internal --to 1
          vmac disk drives sort free               # by free space (or speed, capacity, name)
          vmac disk drives auto                    # back to the storage pool, fastest first
        Changes apply to the next disk placed; the VM can be running.
        """,
        subcommands: [Show.self, Set.self, Add.self, Remove.self, Move.self, Sort.self, Auto.self],
        defaultSubcommand: Show.self)

    struct Reply: Encodable {
        var message: String?
        var mode: String
        var drives: [DriveInfo]
        var warnings: [String]?
    }

    static func print(_ c: VMConfig, json: Bool, all: Bool, message: String? = nil) {
        let pool = StoragePool.load()
        let drives = DriveScanner.scan(bench: pool.bench)
        let rows = DriveInfo.list(c.storage, pool: pool, drives: drives, all: all)
        let mode = c.storage.hasNoDrives ? "none" : c.storage.customDrives ? "custom" : "auto"
        let warnings = c.storage.hasNoDrives ? [StorageSpec.noDrivesWarning] : []
        if json { Output.json(Reply(message: message, mode: mode, drives: rows, warnings: warnings.isEmpty ? nil : warnings)); return }
        if let m = message { Swift.print(m) }
        warnings.forEach { Swift.print("warning: \($0)") }
        if mode != "none" {
            Swift.print(mode == "auto" ? "automatic: the storage pool, fastest first (`vmac disk drives sort` or `set` to choose)"
                                       : "new disks go on the first drive with room, then the next")
        }
        if rows.isEmpty { return }
        Output.table(rows.map { r in
            [r.rank.map(String.init) ?? "-", r.name, r.kind ?? "-", r.speed ?? "-", r.capacity ?? "-", r.usable ?? "-", r.fileSystem ?? "-", r.problem ?? ""]
        }, header: ["#", "NAME", "KIND", "SPEED", "CAPACITY", "USABLE", "FS", "NOTE"])
    }

    /// Applies `change` to the VM's list (starting from the automatic order when it has none) and saves it.
    static func edit(_ g: Globals, _ change: (inout [DriveRef], [Drive], VMConfig) throws -> String) throws {
        let b = try g.bundle()
        let old = try b.loadConfig()
        let pool = StoragePool.load()
        let drives = DriveScanner.scan(bench: pool.bench)
        var refs = pool.rankedRefs(for: old.storage, drives: drives)
        let message = try change(&refs, drives, old)
        var new = old
        new.storage.drives = refs
        new.storage.driveMode = .custom
        _ = try ConfigRules.save(new, old: old, bundle: b)
        print(new, json: g.json, all: false, message: message)
    }

    /// A mounted drive that can hold VM disks.
    static func drive(_ s: String, in drives: [Drive], overrides: Overrides) throws -> Drive {
        guard let d = StoragePool.match(s, in: drives) else {
            throw VMacError(.notFound, "no mounted drive '\(s)'", hint: "`vmac disk drives --all` lists them")
        }
        if let why = d.diskProblem(overrides: overrides) {
            throw VMacError(.storage, "\(d.name) can't hold VM disks: \(why)")
        }
        return d
    }

    /// Index in the list of a selector (a name, UUID, 'internal'), also for drives that aren't connected.
    static func index(_ s: String, in refs: [DriveRef], drives: [Drive]) throws -> Int {
        let d = StoragePool.match(s, in: drives)
        if let i = refs.firstIndex(where: { r in d.map { r.refers(to: $0) } ?? (r.name.lowercased() == s.lowercased() || r.uuid?.lowercased() == s.lowercased()) }) {
            return i
        }
        throw VMacError(.notFound, "'\(s)' isn't in this VM's drive list", hint: "`vmac disk drives` shows it")
    }

    static func position(_ at: Int, count: Int) throws -> Int {
        guard at >= 1 else { throw VMacError(.usage, "positions start at 1") }
        return min(at, count + 1) - 1
    }

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show the VM's drives in priority order.")
        @Flag(name: .long, help: "Also list the drives this VM doesn't use.") var all = false
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                DrivesCmd.print(try globals.bundle().loadConfig(), json: globals.json, all: all)
            }
        }
    }

    struct Set: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Use exactly these drives, in this order.")
        @Argument(help: "Drives, highest priority first: names from `vmac storage list`, volume UUIDs, or 'internal'.") var drives: [String]
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                try DrivesCmd.edit(globals) { refs, mounted, c in
                    var list: [DriveRef] = []
                    for s in drives {
                        let d = try DrivesCmd.drive(s, in: mounted, overrides: c.overrides)
                        if !list.contains(where: { $0.refers(to: d) }) { list.append(DriveRef(d)) }
                    }
                    guard !list.isEmpty else { throw VMacError(.usage, "name at least one drive, or use `vmac disk drives auto`") }
                    refs = list
                    return "drive order: \(list.map(\.name).joined(separator: " → "))"
                }
            }
        }
    }

    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Add a drive to the VM's list (last, or at a position).")
        @Argument(help: "Drive: a name from `vmac storage list`, a volume UUID, or 'internal'.") var drive: String
        @Option(name: .long, help: "Position, 1 = highest priority (default: last).") var at: Int?
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                try DrivesCmd.edit(globals) { refs, mounted, c in
                    let d = try DrivesCmd.drive(drive, in: mounted, overrides: c.overrides)
                    refs.removeAll { $0.refers(to: d) }
                    let i = try at.map { try DrivesCmd.position($0, count: refs.count) } ?? refs.count
                    refs.insert(DriveRef(d), at: i)
                    return "added \(d.name) at position \(i + 1)"
                }
            }
        }
    }

    struct Remove: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Stop putting new disks on a drive (its existing disks stay).",
            discussion: "Removing the last drive leaves the VM with none: it won't start until you add one.")
        @Argument(help: "Drive name, volume UUID, or 'internal'.") var drive: String
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                try DrivesCmd.edit(globals) { refs, mounted, _ in
                    let i = try DrivesCmd.index(drive, in: refs, drives: mounted)
                    let r = refs.remove(at: i)
                    return "removed \(r.name); disks already on it stay there"
                }
            }
        }
    }

    struct Move: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Move a drive to another position in the list.")
        @Argument(help: "Drive name, volume UUID, or 'internal'.") var drive: String
        @Option(name: .long, help: "New position, 1 = highest priority.") var to: Int
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                try DrivesCmd.edit(globals) { refs, mounted, _ in
                    let i = try DrivesCmd.index(drive, in: refs, drives: mounted)
                    let r = refs.remove(at: i)
                    let j = try DrivesCmd.position(to, count: refs.count)
                    refs.insert(r, at: j)
                    return "moved \(r.name) to position \(j + 1)"
                }
            }
        }
    }

    struct Sort: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Sort the VM's drives by speed, free space, capacity or name.",
            discussion: "Sorting writes the order once; rearrange it afterwards with `move`. Drives that aren't connected go last.")
        @Argument(help: "speed (fastest first), free (most free space first), capacity (largest first) or name.") var order: String
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let by = try DriveSort.parse(order)
                try DrivesCmd.edit(globals) { refs, mounted, _ in
                    let connected = by.sorted(refs.compactMap { $0.resolve(in: mounted) })
                    let missing = refs.filter { $0.resolve(in: mounted) == nil }
                    refs = connected.map(DriveRef.init) + missing
                    return "sorted by \(by.title.lowercased())"
                }
            }
        }
    }

    struct Auto: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Forget the list: use the storage pool, fastest first.")
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let b = try globals.bundle()
                let old = try b.loadConfig()
                var new = old
                new.storage.customDrives = false
                _ = try ConfigRules.save(new, old: old, bundle: b)
                DrivesCmd.print(new, json: globals.json, all: false, message: "automatic: the storage pool, fastest first")
            }
        }
    }
}
