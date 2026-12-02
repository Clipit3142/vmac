import Foundation

/// Finds the VM a command refers to (PLAN.md §6, D5: forward only).
///
/// Order: explicit `--vm` → `$VMAC_VM` → cwd is a VM folder → exactly one VM folder below cwd.
/// In strict scope (`VMAC_SCOPE=strict`, set by the MCP server and the skill) a VM must be at or below the
/// scope root and registry names are not consulted.
public struct Discovery: Sendable {
    public static let maxDepth = 6
    /// Folders a search below cwd may look at, so running from `/` or a huge tree stays quick.
    public static let maxVisits = 20_000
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
        let (found, complete) = search(cwd)
        if !complete && found.count != 1 {
            throw VMacError(.timeout, "looking for a VM below \(cwd.path) took too long (a folder there is slow to open)",
                            hint: "pass --vm <path|name>, or cd into the VM folder")
        }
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
        // Something spelled like a path is a path: don't fall back to a name search.
        if s.contains("/") || s.hasPrefix("~") || s == "." || s == ".." {
            throw VMacError(.notFound, "no VM folder at \(url.standardizedFileURL.path)",
                            hint: "a VM folder holds vmac.json; `vmac list` shows the VMs vmac knows")
        }
        // Name lookup: VMs below cwd first, then (humans only) the registry.
        // A registered VM of that name at or below cwd is what the search would find; skip the walk.
        let registered = strict ? [] : Registry.load().live.filter { $0.name == s }
        let below = registered.filter { $0.path == cwd.path || $0.path.hasPrefix(cwd.path + "/") }
        if below.count == 1, VMBundle(root: URL(fileURLWithPath: below[0].path)).exists {
            return VMBundle(root: URL(fileURLWithPath: below[0].path))
        }
        let (found, complete) = search(cwd)
        if let m = found.first(where: { (try? $0.loadConfig().name) == s }) { return m }
        if let e = registered.first {
            return VMBundle(root: URL(fileURLWithPath: e.path))
        }
        throw VMacError(.notFound, "no VM named or located at '\(s)'" + (strict ? " inside \(scopeRoot.path)" : ""),
                        hint: complete ? nil : "the search below \(cwd.path) stopped early (a folder there is slow to open); pass the VM's path")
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
    public func findBelow(_ dir: URL) -> [VMBundle] { search(dir).found }

    /// `findBelow` with a time limit: a folder that is slow to open (cloud-synced, a stalled disk) can block
    /// `open()` for minutes, so the walk runs on its own thread and the caller gets what it found so far.
    public func search(_ dir: URL, within seconds: TimeInterval = Self.searchSeconds) -> (found: [VMBundle], complete: Bool) {
        final class Box: @unchecked Sendable {
            let lock = NSLock(); var found: [VMBundle] = []
            func add(_ b: VMBundle) { lock.lock(); found.append(b); lock.unlock() }
            var snapshot: [VMBundle] { lock.lock(); defer { lock.unlock() }; return found }
        }
        let box = Box(), done = DispatchSemaphore(value: 0)
        let walker = self
        Thread.detachNewThread {
            walker.walk(dir) { box.add($0) }
            done.signal()
        }
        let complete = done.wait(timeout: .now() + seconds) == .success
        return (box.snapshot, complete)
    }

    public static let searchSeconds: TimeInterval = 5

    func walk(_ dir: URL, found: (VMBundle) -> Void) {
        var queue: [(URL, Int)] = [(dir, 0)]
        var next = 0
        let fm = FileManager.default
        let skipMounts = Self.unsearchableMounts()
        while next < queue.count, next < Self.maxVisits {
            let (d, depth) = queue[next]
            next += 1
            let b = VMBundle(root: d)
            if b.exists { found(b); continue }
            guard depth < Self.maxDepth,
                  let items = try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for u in items {
                guard let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      v.isDirectory == true, v.isSymbolicLink != true,
                      !Self.skipNames.contains(u.lastPathComponent), !skipMounts.contains(u.path) else { continue }
                queue.append((u, depth + 1))
            }
        }
    }

    /// Mount points a search must not open: automounts (opening `/home` can block for minutes), network
    /// shares and device file systems. Read from the mount table without waiting on any mount.
    static func unsearchableMounts() -> Set<String> {
        var list: UnsafeMutablePointer<statfs>?
        let n = getmntinfo(&list, MNT_NOWAIT)
        guard n > 0, let list else { return [] }
        let kinds: Set<String> = ["autofs", "devfs", "nfs", "smbfs", "afpfs", "webdav", "cifs", "ftp", "fdesc"]
        var out: Set<String> = []
        for i in 0..<Int(n) {
            var m = list[i]
            let type = withUnsafeBytes(of: &m.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let path = withUnsafeBytes(of: &m.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard kinds.contains(type) || m.f_flags & UInt32(MNT_LOCAL) == 0 else { continue }
            out.insert(path)
            let data = "/System/Volumes/Data"   // firmlinked: /home is /System/Volumes/Data/home
            if path.hasPrefix(data + "/") { out.insert(String(path.dropFirst(data.count))) }
        }
        return out
    }

    public func relative(_ u: URL) -> String {
        let p = u.standardizedFileURL.path, c = cwd.path
        if p == c { return "." }
        return p.hasPrefix(c + "/") ? String(p.dropFirst(c.count + 1)) : p
    }
}
