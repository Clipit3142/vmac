import ArgumentParser
import Foundation
import VMacCore

// `vmac share …`: host folders the guest sees under /Volumes/My Shared Files (PLAN.md §3.3, opt-in,
// read-only unless asked). Changes reach a running VM at once when it started with at least one share.

struct ShareCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "share",
        abstract: "Share host folders with the guest (read-only unless --rw).",
        discussion: """
        The guest sees each shared folder under /Volumes/My Shared Files/<name>.
          vmac share add ~/src --rw
          vmac share add ~/Downloads/assets --name assets
          vmac share set assets --rw          # change access (or --read-only, --rename NEW)
          vmac share remove assets
        A running VM gets the change at once if it started with at least one shared folder; otherwise at its next start.
        """,
        subcommands: [ListShares.self, Add.self, Set.self, Remove.self, Apply.self], defaultSubcommand: ListShares.self)

    static let guestRoot = "/Volumes/My Shared Files"

    struct Row: Encodable { var name: String, host: String, access: String, guest: String, missing: Bool }

    struct ListShares: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "List the shared folders.")
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let c = try globals.bundle().loadConfig()
                let rows = c.shares.map { s in
                    Row(name: s.name, host: Paths.tildify(Paths.expandTilde(s.host)), access: s.readOnly ? "read-only" : "read-write",
                        guest: "\(guestRoot)/\(s.name)", missing: !FileManager.default.fileExists(atPath: Paths.expandTilde(s.host)))
                }
                if globals.json { Output.json(rows); return }
                if rows.isEmpty { print("no shared folders (add one with `vmac share add PATH`)"); return }
                Output.table(rows.map { [$0.name, $0.host + ($0.missing ? " (missing)" : ""), $0.access, $0.guest] },
                             header: ["NAME", "HOST FOLDER", "ACCESS", "IN GUEST"])
            }
        }
    }

    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Share a host folder with the guest.")
        @Argument(help: "Host folder.") var path: String
        @Option(name: .long, help: "Name in the guest (default: the folder's name).") var name: String?
        @Flag(name: .long, help: "Let the guest change files (default: read-only).") var rw = false
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let b = try globals.bundle()
                let old = try b.loadConfig()
                let url = URL(fileURLWithPath: Paths.expandTilde(path)).standardizedFileURL
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                    throw VMacError(.usage, "\(url.path) isn't a folder")
                }
                let n = name ?? url.lastPathComponent
                try ShareCmd.checkName(n)
                guard !old.shares.contains(where: { $0.name == n }) else {
                    throw VMacError(.usage, "there's already a shared folder called '\(n)'", hint: "pick another with --name, or `vmac share remove \(n)` first")
                }
                var new = old
                new.shares.append(ShareSpec(host: url.path, name: n, readOnly: !rw))
                try ShareSync.save(b, old: old, new: new, json: globals.json, done: "shared \(Paths.tildify(url.path)) as \(guestRoot)/\(n) (\(rw ? "read-write" : "read-only"))")
            }
        }
    }

    static func checkName(_ n: String) throws {
        guard !n.isEmpty, !n.contains("/"), !n.hasPrefix(".") else { throw VMacError(.usage, "share names can't be empty, start with a dot or contain /") }
    }

    static func index(of name: String, in c: VMConfig) throws -> Int {
        guard let i = c.shares.firstIndex(where: { $0.name == name }) else {
            throw VMacError(.notFound, "no shared folder '\(name)'",
                            hint: c.shares.isEmpty ? "add one with `vmac share add PATH`" : "one of: \(c.shares.map(\.name).joined(separator: ", "))")
        }
        return i
    }

    struct Set: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Change a shared folder: its access or its name in the guest.",
            discussion: """
              vmac share set assets --rw              let the guest change files
              vmac share set assets --read-only       back to read-only
              vmac share set assets --rename art      now /Volumes/My Shared Files/art
            """)
        @Argument(help: "Share name, as `vmac share list` shows it.") var name: String
        @Flag(name: .long, help: "Let the guest change files.") var rw = false
        @Flag(name: .customLong("read-only"), help: "Make it read-only.") var readOnly = false
        @Option(name: .long, help: "New name in the guest.") var rename: String?
        @OptionGroup var globals: Globals

        func validate() throws {
            if rw && readOnly { throw ValidationError("--rw and --read-only can't be used together") }
            if !rw && !readOnly && rename == nil { throw ValidationError("nothing to change: give --rw, --read-only or --rename") }
        }

        func run() throws {
            try runSync(json: globals.json) {
                let b = try globals.bundle()
                let old = try b.loadConfig()
                let i = try ShareCmd.index(of: name, in: old)
                var new = old
                var done: [String] = []
                if rw || readOnly, new.shares[i].readOnly != readOnly {
                    new.shares[i].readOnly = readOnly
                    done.append(readOnly ? "read-only" : "read-write")
                }
                if let r = rename, r != name {
                    try ShareCmd.checkName(r)
                    guard !old.shares.contains(where: { $0.name == r }) else {
                        throw VMacError(.usage, "there's already a shared folder called '\(r)'")
                    }
                    new.shares[i].name = r
                    done.append("now \(guestRoot)/\(r)")
                }
                if done.isEmpty {
                    Output.done(globals.json, "\(name) is already \(old.shares[i].readOnly ? "read-only" : "read-write")")
                    return
                }
                try ShareSync.save(b, old: old, new: new, json: globals.json, done: "\(name): \(done.joined(separator: ", "))")
            }
        }
    }

    struct Remove: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Stop sharing a folder (by its name in `vmac share list`).")
        @Argument(help: "Share name.") var name: String
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let b = try globals.bundle()
                let old = try b.loadConfig()
                _ = try ShareCmd.index(of: name, in: old)
                var new = old
                new.shares.removeAll { $0.name == name }
                try ShareSync.save(b, old: old, new: new, json: globals.json, done: "stopped sharing \(name)")
            }
        }
    }

    struct Apply: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Push vmac.json's shared folders to the running VM (after editing them elsewhere).", shouldDisplay: false)
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let b = try globals.bundle()
                let c = try b.loadConfig()
                guard b.runningPID != nil else { throw VMacError(.wrongState, "\(c.name) isn't running; shared folders apply when it starts") }
                _ = try ControlClient(bundle: b).post("/v1/shares", SharesRequest(shares: c.shares)).check()
                if !globals.json { print("shared folders applied to the running VM") }
            }
        }
    }
}

enum ShareSync {
    /// Saves a change to the shared folders and pushes it to the running VM if there is one.
    static func save(_ b: VMBundle, old: VMConfig, new: VMConfig, json: Bool, done: String) throws {
        if b.runningPID == nil, b.hasSavedState, old.shares.isEmpty != new.shares.isEmpty {
            throw VMacError(.wrongState, "\(new.name) is suspended; \(new.shares.isEmpty ? "removing its last" : "adding its first") shared folder changes its devices, so the saved session couldn't resume",
                            hint: "`vmac start`, then `vmac stop --shutdown`, then try again (or `vmac start --discard-state`)")
        }
        let check = ConfigRules.validate(new, against: old, caps: ConfigRules.caps(for: b, current: old))
        if let e = check.errors.first { throw e.asError }
        _ = try ConfigRules.save(new, old: old, bundle: b)
        let live = push(b, new.shares)
        if json { Output.json(NetEditReply(message: done, live: live ?? "not running", warnings: check.warnings.isEmpty ? nil : check.warnings)); return }
        print(done)
        check.warnings.forEach { print("warning: \($0)") }
        if let l = live { print(l) }
    }

    /// Applies the list to a running VM. Returns what happened, or nil if it isn't running.
    static func push(_ b: VMBundle, _ shares: [ShareSpec]) -> String? {
        guard b.runningPID != nil else { return nil }
        do {
            _ = try ControlClient(bundle: b).post("/v1/shares", SharesRequest(shares: shares)).check()
            return "the running VM has it now"
        } catch let e as VMacError {
            return "note: \(e.message)"
        } catch {
            return "note: \(error.localizedDescription)"
        }
    }
}
