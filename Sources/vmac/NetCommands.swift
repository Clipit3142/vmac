import ArgumentParser
import Foundation
import VMacCore

// `vmac net …`: what a `network: vmac` guest may reach, port forwards and the traffic log (PLAN.md §7).
// Changes reach a running VM at once.

struct NetCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "net",
        abstract: "Network rules, port forwards and the traffic log (network mode vmac).",
        discussion: """
        With network mode vmac (the default for new VMs) the guest reaches the internet but not this Mac or your LAN.
          vmac net allow github.com            # a name covers its subdomains
          vmac net block internet              # allow-list mode: only what you allow
          vmac net allow 192.168.1.20          # one LAN address; `allow lan` for all of it, `allow host` for this Mac
          vmac net forward 8080:80             # this Mac's 127.0.0.1:8080 reaches the guest's port 80
          vmac net log -f                      # watch connections, blocks and lookups
        Rules: the longest matching address prefix wins; a name rule beats an address rule, but a name never opens
        this Mac or the LAN. The guest sees this Mac as host.vmac.internal once you `allow host`.
        """,
        subcommands: [Show.self, Allow.self, Block.self, Remove.self, Reset.self, Forward.self, Log.self, Test.self, Apply.self],
        defaultSubcommand: Show.self)

    struct ShowReply: Encodable {
        var mode: String
        var allow: [String], block: [String], forward: [String]
        var log: Bool
        var logPath: String
        var running: NetRouter.Status?
    }

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "show", abstract: "Show the mode, rules, forwards and counters.")
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let b = try globals.bundle()
                let c = try b.loadConfig()
                let n = c.network
                var live: NetRouter.Status?
                if b.runningPID != nil { live = try? ControlClient(bundle: b).get("/v1/net").check().decode(NetReply.self).status }
                let logPath = b.dotDir.appendingPathComponent("net.log").path
                if globals.json {
                    Output.json(ShowReply(mode: n.mode.rawValue, allow: n.allow, block: n.block, forward: n.forward, log: n.log, logPath: logPath, running: live))
                    return
                }
                switch n.mode {
                case .vmac:
                    let allowList = n.block.contains("internet") || n.block.contains("0.0.0.0/0")
                    print("network: vmac (vmac's router: \(allowList ? "only what you allow" : "internet yes, this Mac and the LAN only if allowed"))")
                case .nat: print("network: nat (Apple's NAT: the guest can reach this Mac's services and your LAN)")
                case .none: print("network: none (no network device)")
                case .bridged: print("network: bridged (needs an entitlement vmac doesn't have)")
                }
                if n.mode != .vmac {
                    print("  switch with `vmac config set network.mode=vmac` (takes effect at the next start)")
                    if !(n.allow.isEmpty && n.block.isEmpty && n.forward.isEmpty) { print("  the rules below wait for mode vmac") }
                }
                if n.mode == .vmac { print("guest:   \(NetRouter.guestIP), gateway and DNS \(NetRouter.gateway); this Mac is \(NetRouter.hostAliasName) (if allowed)") }
                let allowList = n.block.contains("internet") || n.block.contains("0.0.0.0/0")
                print("built in:")
                print("  \(allowList ? "block" : "allow")  internet\(allowList ? "        (allow-list mode)" : "")")
                print("  \(n.allow.contains("lan") ? "allow" : "block")  lan             \(NetPolicy.lanRanges.joined(separator: " "))")
                print("  \(n.allow.contains("host") ? "allow" : "block")  host            this Mac's own addresses")
                let mine = n.allow.filter { !["internet", "lan", "host"].contains($0) }.map { ("allow", $0) }
                    + n.block.filter { !["internet", "lan", "host"].contains($0) }.map { ("block", $0) }
                print(mine.isEmpty ? "your rules: none" : "your rules:")
                for (v, t) in mine { print("  \(v)  \(t)") }
                print(n.forward.isEmpty ? "forwards: none" : "forwards:")
                for f in n.forward {
                    if let p = try? PortForward.parse(f) { print("  \(p.bind):\(p.hostPort) → guest port \(p.guestPort)") }
                }
                print("log:     \(n.log ? Paths.tildify(logPath) + " (vmac net log)" : "off")")
                if let s = live {
                    print("now:     \(s.leased ? "guest has its address" : "guest has no address yet"); \(s.stats.activeTCP) TCP and \(s.stats.activeUDP) UDP flows open; \(s.stats.tcpOpened) connections, \(s.stats.blocked) blocked, \(s.stats.dnsQueries) lookups since start")
                    for p in s.forwards where !n.forward.contains(p) { print("  note: forward \(p) still listens") }
                    let missing = n.forward.filter { f in !s.forwards.contains { (try? PortForward.parse(f))?.description == $0 } }
                    for m in missing { print("  note: forward \(m) isn't listening (port taken? see `vmac net log`)") }
                } else if b.runningPID != nil && n.mode == .vmac {
                    print("now:     running, but it started with another network mode; restart it to use vmac")
                }
            }
        }
    }

    struct Allow: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Allow addresses, CIDRs, names, or host / lan / internet.")
        @Argument(help: "What to allow, e.g. github.com 10.0.0.5 192.168.1.0/24 host lan internet.") var targets: [String]
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                try NetSync.edit(globals, done: "allowed \(targets.joined(separator: ", "))") { n in
                    for t in targets {
                        let r = try NetPolicy.normalize(t)
                        n.block.removeAll { $0 == r || (r == "internet" && $0 == "0.0.0.0/0") }
                        if r == "internet" { n.allow.removeAll { $0 == "0.0.0.0/0" }; continue }   // allowed by default
                        if !n.allow.contains(r) { n.allow.append(r) }
                    }
                }
            }
        }
    }

    struct Block: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Block addresses, CIDRs, names, or host / lan / internet.")
        @Argument(help: "What to block, e.g. example.com 1.2.3.4 internet.") var targets: [String]
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                try NetSync.edit(globals, done: "blocked \(targets.joined(separator: ", "))") { n in
                    for t in targets {
                        let r = try NetPolicy.normalize(t)
                        n.allow.removeAll { $0 == r }
                        if r == "lan" || r == "host" { continue }   // blocked by default
                        if !n.block.contains(r) { n.block.append(r) }
                    }
                }
            }
        }
    }

    struct Remove: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Drop your rules for these targets (back to the built-in behavior).")
        @Argument(help: "Targets as `vmac net` lists them.") var targets: [String]
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                try NetSync.edit(globals, done: "removed the rules for \(targets.joined(separator: ", "))") { n in
                    for t in targets {
                        let r = (try? NetPolicy.normalize(t)) ?? t
                        guard n.allow.contains(r) || n.block.contains(r) else {
                            throw VMacError(.notFound, "no rule for '\(t)'", hint: "`vmac net` lists them")
                        }
                        n.allow.removeAll { $0 == r }; n.block.removeAll { $0 == r }
                    }
                }
            }
        }
    }

    struct Reset: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Drop all your rules (forwards stay).")
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                try NetSync.edit(globals, done: "rules reset: internet allowed, this Mac and the LAN blocked") { n in n.allow = []; n.block = [] }
            }
        }
    }

    struct Forward: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Forward ports from this Mac to the guest (TCP).",
            discussion: """
              vmac net forward 8080:80               this Mac's 127.0.0.1:8080 → the guest's port 80
              vmac net forward 0.0.0.0:2222:22       also reachable from your LAN
              vmac net forward --remove 8080         stop forwarding (by host port or as listed)
              vmac net forward                       list them
            """)
        @Argument(help: "[BIND:]HOSTPORT:GUESTPORT") var forwards: [String] = []
        @Option(name: .long, help: "Stop a forward (its host port, or as listed).") var remove: [String] = []
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                if forwards.isEmpty && remove.isEmpty {
                    let n = try globals.bundle().loadConfig().network
                    if globals.json { Output.json(n.forward); return }
                    if n.forward.isEmpty { print("no port forwards (add one with `vmac net forward 8080:80`)") }
                    for f in n.forward { if let p = try? PortForward.parse(f) { print("\(p.bind):\(p.hostPort) → guest port \(p.guestPort)") } }
                    return
                }
                let added = try forwards.map(PortForward.parse)
                let what = (added.map { "forwarding \($0.bind):\($0.hostPort) → guest port \($0.guestPort)" } + remove.map { "stopped forwarding \($0)" })
                try NetSync.edit(globals, done: what.joined(separator: "; ")) { n in
                    for r in remove {
                        let before = n.forward.count
                        n.forward.removeAll { f in
                            guard let p = try? PortForward.parse(f) else { return f == r }
                            return p.description == r || "\(p.hostPort)" == r || (try? PortForward.parse(r))?.description == p.description
                        }
                        if n.forward.count == before { throw VMacError(.notFound, "no forward '\(r)'", hint: "`vmac net forward` lists them") }
                    }
                    for p in added {
                        n.forward.removeAll { (try? PortForward.parse($0)).map { $0.bind == p.bind && $0.hostPort == p.hostPort } ?? false }
                        n.forward.append(p.description)
                    }
                }
            }
        }
    }

    struct Log: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show the traffic log: connections, blocks and lookups.")
        @Option(name: [.customShort("n"), .long], help: "Lines to show.") var lines = 40
        @Flag(name: [.short, .long], help: "Keep printing new lines.") var follow = false
        @Flag(name: .long, help: "Turn logging on.") var on = false
        @Flag(name: .long, help: "Turn logging off.") var off = false
        @Flag(name: .long, help: "Only blocked traffic.") var blocked = false
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                if on || off {
                    guard !(on && off) else { throw VMacError(.usage, "--on or --off, not both") }
                    try NetSync.edit(globals, done: "traffic log \(on ? "on" : "off")") { $0.log = on }
                    return
                }
                let b = try globals.bundle()
                let path = b.dotDir.appendingPathComponent("net.log").path
                guard FileManager.default.fileExists(atPath: path) else {
                    if globals.json { Output.json([LogLine]()) } else { print("no traffic log yet (it starts when the VM runs with network mode vmac)") }
                    return
                }
                if globals.json {
                    try LogLine.emit(path: path, lines: lines, follow: follow, filter: { !blocked || $0.kind == "block" }, parse: LogLine.netLine)
                    return
                }
                let tail = Process()
                if blocked {
                    tail.executableURL = URL(fileURLWithPath: "/bin/sh")
                    let n = max(1, lines)
                    tail.arguments = ["-c", follow ? "/usr/bin/tail -n 100000 -F \"$1\" | /usr/bin/grep --line-buffered ' block '"
                                                   : "/usr/bin/grep ' block ' \"$1\" | /usr/bin/tail -n \(n)", "sh", path]
                } else {
                    tail.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
                    tail.arguments = ["-n", "\(max(1, lines))"] + (follow ? ["-F"] : []) + [path]
                }
                try tail.run()
                tail.waitUntilExit()
            }
        }
    }

    struct Test: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Say whether the guest may reach an address or name, and why.")
        @Argument(help: "An address or a name.") var target: String
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let c = try globals.bundle().loadConfig()
                let host = NetRouter.scanHostAddresses()
                let p = NetPolicy(allow: c.network.allow, block: c.network.block, hostAddresses: host + [NetRouter.hostAlias])
                var rows: [[String: String]] = []
                if let ip = IPv4(target) {
                    let v = p.decide(ip)
                    rows.append(["target": target, "verdict": v.allow ? "allow" : "block", "reason": v.reason])
                } else {
                    let name = try NetPolicy.normalize(target)
                    if let v = p.decideName(name), !v.allow {
                        rows.append(["target": name, "verdict": "block", "reason": "\(v.reason) (its lookups fail)"])
                    } else {
                        let addrs = Self.resolve(name)
                        if addrs.isEmpty { throw VMacError(.notFound, "\(name) doesn't resolve on this Mac") }
                        for a in addrs {
                            let v = p.decide(a, names: [name])
                            rows.append(["target": "\(name) \(a)", "verdict": v.allow ? "allow" : "block", "reason": v.reason])
                        }
                    }
                }
                if globals.json { Output.json(rows); return }
                for r in rows { print("\(r["verdict"]!)  \(r["target"]!)  (\(r["reason"]!))") }
                if c.network.mode != .vmac { print("note: \(c.name) uses network mode \(c.network.mode.rawValue), where these rules don't apply") }
            }
        }

        static func resolve(_ name: String) -> [IPv4] {
            var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM, ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
            var res: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(name, nil, &hints, &res) == 0 else { return [] }
            defer { freeaddrinfo(res) }
            var out: [IPv4] = []
            var p = res
            while let a = p {
                if let sa = a.pointee.ai_addr {
                    let ip = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { IPv4(UInt32(bigEndian: $0.pointee.sin_addr.s_addr)) }
                    if !out.contains(ip) { out.append(ip) }
                }
                p = a.pointee.ai_next
            }
            return out
        }
    }

    struct Apply: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Push vmac.json's network rules to the running VM.", shouldDisplay: false)
        @OptionGroup var globals: Globals
        func run() throws {
            try runSync(json: globals.json) {
                let b = try globals.bundle()
                let c = try b.loadConfig()
                guard b.runningPID != nil else { throw VMacError(.wrongState, "\(c.name) isn't running; the rules apply when it starts") }
                let r = try ControlClient(bundle: b).post("/v1/net", c.network).check().decode(NetReply.self)
                if globals.json { Output.json(r); return }
                r.problems.forEach { print("warning: \($0)") }
                print("network rules applied to the running VM")
            }
        }
    }
}

struct NetEditReply: Encodable { var message: String; var live: String; var warnings: [String]? }

enum NetSync {
    /// Edits the network settings, saves them, and pushes them to the running VM.
    static func edit(_ globals: Globals, done: String, _ change: (inout NetworkSpec) throws -> Void) throws {
        let b = try globals.bundle()
        let old = try b.loadConfig()
        var new = old
        try change(&new.network)
        let warnings = try ConfigRules.save(new, old: old, bundle: b)
        let live = push(b, new.network, running: old)
        if globals.json {
            Output.json(NetEditReply(message: done, live: live ?? "not running", warnings: warnings.isEmpty ? nil : warnings))
            return
        }
        print(done)
        warnings.forEach { print("warning: \($0)") }
        if let l = live { print(l) }
    }

    /// Sends the settings to a running VM. Returns what happened, or nil if it isn't running.
    static func push(_ b: VMBundle, _ spec: NetworkSpec, running cfg: VMConfig) -> String? {
        guard b.runningPID != nil else { return nil }
        do {
            let r = try ControlClient(bundle: b).post("/v1/net", spec).check().decode(NetReply.self)
            return (r.problems.map { "warning: \($0)" } + ["the running VM has it now"]).joined(separator: "\n")
        } catch let e as VMacError {
            return "note: \(e.message)"
        } catch {
            return "note: \(error.localizedDescription)"
        }
    }
}
