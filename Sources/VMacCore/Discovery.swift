import Foundation

/// Finds the VM a command refers to (PLAN.md §6, D5: forward only).
///
/// Order: explicit `--vm` → `$VMAC_VM` → cwd is a VM folder → exactly one VM folder below cwd.
/// In strict scope (`VMAC_SCOPE=strict`, set by the MCP server and the skill) a VM must be at or below the
/// scope root and registry names are not consulted.
public struct Discovery: Sendable {
    public static let maxDepth = 6
    static let skipNames: Set<String> = ["node_modules", "Library", ".git", ".build", "DerivedData", "Pods", ".Trash"]

    public var cwd: URL
    public var strict: Bool
    public var scopeRoot: URL

    public init(cwd: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
                environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.cwd = cwd.standardizedFileURL
        self.strict = environment["VMAC_SCOPE"]?.lowercased() == "strict"
        self.scopeRoot = environment["VMAC_SCOPE_ROOT"].map { URL(fileURLWithPath: $0).standardizedFileURL } ?? self.cwd
    }

    public func resolve(_ selector: String?, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> VMBundle {
        // Whatever path found it (selector, $VMAC_VM, cwd, search below), strict scope gets the last word:
        // a cwd outside the scope root must not open a way out.
        let b = try find(selector, environment: environment)
        try checkScope(b)
        return b
    }

    func find(_ selector: String?, environment: [String: String]) throws -> VMBundle {
        if let s = selector ?? environment["VMAC_VM"], !s.isEmpty {
            return try resolveSelector(s)
        }
        let here = VMBundle(root: cwd)
        if here.exists { return here }
        let found = findBelow(cwd)
        switch found.count {
        case 1: return found[0]
        case 0:
            throw VMacError(.notFound, "no VM in \(cwd.path) or below it",
                            hint: strict ? "agents can only reach VMs inside their working folder"
                                         : "cd into a VM folder, pass --vm <path|name>, or create one with `vmac create <name>`")
        default:
            let list = found.map { "  " + relative($0.root) }.joined(separator: "\n")
            throw VMacError(.usage, "several VMs below \(cwd.path); pick one with --vm:\n\(list)")
        }
    }

    func resolveSelector(_ s: String) throws -> VMBundle {
        let expanded = Paths.expandTilde(s)
        let url = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : cwd.appendingPathComponent(expanded)
        let b = VMBundle(root: url)
        if b.exists {
            try checkScope(b)
            return b
        }
        // Name lookup: VMs below cwd first, then (humans only) the registry.
        if let m = findBelow(cwd).first(where: { (try? $0.loadConfig().name) == s }) { return m }
        if !strict, let e = Registry.load().live.first(where: { $0.name == s }) {
            return VMBundle(root: URL(fileURLWithPath: e.path))
        }
        throw VMacError(.notFound, "no VM named or located at '\(s)'" + (strict ? " inside \(scopeRoot.path)" : ""))
    }

    func checkScope(_ b: VMBundle) throws {
        guard strict else { return }
        let root = scopeRoot.resolvingSymlinksInPath().path
        let p = b.root.resolvingSymlinksInPath().path
        guard p == root || p.hasPrefix(root + "/") else {
            throw VMacError(.notFound, "\(b.root.path) is outside this agent's scope (\(root))",
                            hint: "agents can only control VMs at or below the folder they were started in")
        }
    }

    /// VM folders at or below `dir`, breadth-first, bounded depth; doesn't descend into VM folders.
    public func findBelow(_ dir: URL) -> [VMBundle] {
        var result: [VMBundle] = []
        var queue: [(URL, Int)] = [(dir, 0)]
        let fm = FileManager.default
        while !queue.isEmpty {
            let (d, depth) = queue.removeFirst()
            let b = VMBundle(root: d)
            if b.exists { result.append(b); continue }
            guard depth < Self.maxDepth,
                  let items = try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for u in items {
                guard let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      v.isDirectory == true, v.isSymbolicLink != true,
                      !Self.skipNames.contains(u.lastPathComponent) else { continue }
                queue.append((u, depth + 1))
            }
        }
        return result
    }

    public func relative(_ u: URL) -> String {
        let p = u.standardizedFileURL.path, c = cwd.path
        if p == c { return "." }
        return p.hasPrefix(c + "/") ? String(p.dropFirst(c.count + 1)) : p
    }
}
