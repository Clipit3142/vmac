import Foundation

/// What the guest may reach under `network: vmac` (PLAN.md §7).
///
/// Built in: the internet is allowed; this Mac ("host"), private and link-local networks ("lan") and reserved
/// ranges are blocked. Rules add to or override that:
/// - addresses and CIDRs: the longest prefix wins; a rule for the same range as a built-in one replaces it;
/// - names (`github.com` also covers its subdomains): matched against the names the guest looked up through
///   vmac's DNS for that address; the most specific name wins and a block wins ties;
/// - a name rule beats an address rule, except that a name never opens the host or LAN (allow those by
///   address, `host` or `lan`), so a DNS answer can't be used to reach them.
public struct NetPolicy: Sendable {
    public struct Verdict: Sendable, Equatable {
        public var allow: Bool
        public var reason: String
    }

    struct Entry: Sendable {
        var net: IPv4, prefix: Int, allow: Bool, label: String
        /// A built-in block of the host/LAN/reserved ranges: name rules can't lift it.
        var guarded: Bool
        func contains(_ ip: IPv4) -> Bool { prefix == 0 || ip.raw >> (32 - prefix) == net.raw >> (32 - prefix) }
    }

    public static let lanRanges = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "169.254.0.0/16"]
    static let reservedRanges = ["0.0.0.0/8", "127.0.0.0/8", "224.0.0.0/4", "240.0.0.0/4"]

    var entries: [Entry] = []          // longest prefix first
    var domains: [String: Bool] = [:]

    /// `hostAddresses`: this Mac's own addresses plus the guest-side alias for it.
    public init(allow: [String], block: [String], hostAddresses: [IPv4]) {
        var table: [String: Entry] = [:]   // keyed by "net/prefix"
        func put(_ cidr: String, allow: Bool, label: String, guarded: Bool) {
            guard case .cidr(let n, let p)? = try? Self.parse(cidr) else { return }
            table["\(n)/\(p)"] = Entry(net: n, prefix: p, allow: allow, label: label, guarded: guarded)
        }
        put("0.0.0.0/0", allow: true, label: "internet", guarded: false)
        for r in Self.lanRanges { put(r, allow: false, label: "lan", guarded: true) }
        for r in Self.reservedRanges { put(r, allow: false, label: "reserved", guarded: true) }
        for a in hostAddresses { put("\(a)/32", allow: false, label: "host", guarded: true) }

        func apply(_ rule: String, allow: Bool) {
            guard let t = try? Self.parse(rule) else { return }
            let label = "rule: \(allow ? "allow" : "block") \(rule)"
            switch t {
            case .cidr(let n, let p): table["\(n)/\(p)"] = Entry(net: n, prefix: p, allow: allow, label: label, guarded: false)
            case .domain(let d): domains[d] = allow
            case .keyword(let k):
                let ranges: [String] = switch k {
                case "internet": ["0.0.0.0/0"]
                case "lan": Self.lanRanges
                default: hostAddresses.map { "\($0)/32" }
                }
                for r in ranges { put(r, allow: allow, label: label, guarded: false) }
            }
        }
        allow.forEach { apply($0, allow: true) }
        block.forEach { apply($0, allow: false) }   // a target in both lists ends up blocked
        entries = table.values.sorted { $0.prefix > $1.prefix }
    }

    public func decide(_ ip: IPv4, names: [String] = []) -> Verdict {
        let c = entries.first { $0.contains(ip) } ?? Entry(net: .zero, prefix: 0, allow: false, label: "default", guarded: false)
        if let (domain, allow) = domainRule(names) {
            if !allow { return Verdict(allow: false, reason: "rule: block \(domain)") }
            if c.guarded && !c.allow { return Verdict(allow: false, reason: "\(c.label) (names can't open it)") }
            return Verdict(allow: true, reason: "rule: allow \(domain)")
        }
        return Verdict(allow: c.allow, reason: c.label)
    }

    /// The rule for a name lookup itself (DNS): only name rules count.
    public func decideName(_ name: String) -> Verdict? {
        domainRule([name]).map { Verdict(allow: $0.1, reason: "rule: \($0.1 ? "allow" : "block") \($0.0)") }
    }

    /// The most specific name rule matching any of the names; a block wins ties.
    func domainRule(_ names: [String]) -> (String, Bool)? {
        guard !domains.isEmpty else { return nil }
        var best: (String, Bool, Int)?
        for n in names {
            for (d, allow) in domains where n == d || n.hasSuffix("." + d) {
                let depth = d.split(separator: ".").count
                if best == nil || depth > best!.2 || (depth == best!.2 && !allow) { best = (d, allow, depth) }
            }
        }
        return best.map { ($0.0, $0.1) }
    }

    /// Whether only explicitly allowed destinations are reachable (`block internet`).
    public var isAllowList: Bool { entries.first { $0.prefix == 0 }?.allow == false }

    // MARK: rule syntax

    public enum Target: Hashable, Sendable {
        case cidr(IPv4, Int)
        case domain(String)
        case keyword(String)   // host, lan, internet
    }

    /// Parses a rule: an address, a CIDR, a name (`*.` and a trailing dot are dropped), or host / lan / internet.
    public static func parse(_ raw: String) throws -> Target {
        let s = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if ["host", "lan", "internet"].contains(s) { return .keyword(s) }
        let parts = s.split(separator: "/", omittingEmptySubsequences: false)
        if let ip = IPv4(String(parts[0])) {
            var p = 32
            if parts.count == 2 {
                guard let v = Int(parts[1]), (0...32).contains(v) else { throw VMacError(.usage, "'\(raw)': the prefix length must be 0–32") }
                p = v
            } else if parts.count > 2 { throw VMacError(.usage, "'\(raw)' isn't an address or CIDR") }
            let mask: UInt32 = p == 0 ? 0 : ~UInt32(0) << (32 - p)
            return .cidr(IPv4(ip.raw & mask), p)
        }
        var d = s
        if d.hasPrefix("*.") { d.removeFirst(2) }
        if d.hasSuffix(".") { d.removeLast() }
        let labels = d.split(separator: ".", omittingEmptySubsequences: false)
        let ok = !d.isEmpty && d.count <= 253 && labels.allSatisfy { l in
            !l.isEmpty && l.count <= 63 && l.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        } && labels.last!.contains(where: \.isLetter)
        guard ok else { throw VMacError(.usage, "'\(raw)' isn't an address, CIDR, name, or one of host, lan, internet") }
        return .domain(d)
    }

    /// The canonical spelling stored in vmac.json.
    public static func normalize(_ raw: String) throws -> String {
        switch try parse(raw) {
        case .cidr(let n, let p): p == 32 ? "\(n)" : "\(n)/\(p)"
        case .domain(let d): d
        case .keyword(let k): k
        }
    }
}

/// Which names the guest looked up for which addresses (filled from vmac's DNS answers).
struct NameCache {
    private var map: [IPv4: [String: Date]] = [:]
    static let minLifetime: TimeInterval = 3600   // apps keep addresses longer than DNS TTLs say

    mutating func learn(_ ip: IPv4, _ name: String, ttl: UInt32, now: Date = Date()) {
        map[ip, default: [:]][name] = now.addingTimeInterval(max(Self.minLifetime, TimeInterval(ttl)))
        if map.count > 20_000 { prune(now) }
    }

    func names(_ ip: IPv4, now: Date = Date()) -> [String] {
        (map[ip] ?? [:]).filter { $0.value > now }.keys.sorted()
    }

    private mutating func prune(_ now: Date) {
        for (ip, names) in map {
            let live = names.filter { $0.value > now }
            map[ip] = live.isEmpty ? nil : live
        }
        while map.count > 15_000, let k = map.keys.first { map[k] = nil }
    }
}
