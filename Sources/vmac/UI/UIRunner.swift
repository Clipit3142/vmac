import Foundation
import VMacCore

/// Runs this same `vmac` binary as a child process, so the window does exactly what the CLI does.
enum CLI {
    struct Result: Sendable {
        var status: Int32
        var output: String
        var ok: Bool { status == 0 }
        /// The CLI's own "error: … / hint: …" lines, or the last output.
        var message: String {
            let lines = output.split(separator: "\n").map(String.init)
            let errs = lines.filter { $0.hasPrefix("error: ") || $0.hasPrefix("hint: ") }
            return (errs.isEmpty ? Array(lines.suffix(3)) : errs).joined(separator: "\n")
        }
    }

    static var executable: String {
        URL(fileURLWithPath: Bundle.main.executablePath ?? "/usr/bin/false").resolvingSymlinksInPath().path
    }

    /// Runs `vmac <args>`; `line` gets each output line (stdout and stderr merged) as it arrives.
    static func run(_ args: [String], environment: [String: String] = [:],
                    line: @escaping @MainActor (String) -> Void = { _ in }) async -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env.merge(environment) { $1 }
        env["VMAC_SCOPE"] = nil
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        let collector = LineCollector(line)
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { collector.feed(d) }
        }
        do { try p.run() } catch {
            return Result(status: -1, output: "error: couldn't run vmac: \(error.localizedDescription)")
        }
        let status: Int32 = await withCheckedContinuation { cont in
            p.terminationHandler = { cont.resume(returning: $0.terminationStatus) }
        }
        pipe.fileHandleForReading.readabilityHandler = nil
        if let rest = try? pipe.fileHandleForReading.readToEnd() { collector.feed(rest) }
        collector.flush()
        return Result(status: status, output: collector.text)
    }
}

/// Splits streamed output into lines (progress bars use \r) and keeps the whole text.
final class LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var all = Data()
    private let onLine: @MainActor (String) -> Void

    init(_ onLine: @escaping @MainActor (String) -> Void) { self.onLine = onLine }

    var text: String { lock.withLock { String(decoding: all, as: UTF8.self) } }

    func feed(_ d: Data) {
        var lines: [String] = []
        lock.withLock {
            all.append(d)
            buffer.append(d)
            while let i = buffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                let l = String(decoding: buffer[buffer.startIndex..<i], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...i)
                if !l.isEmpty { lines.append(l) }
            }
        }
        deliver(lines)
    }

    func flush() {
        let l: String = lock.withLock { defer { buffer.removeAll() }; return String(decoding: buffer, as: UTF8.self) }
        if !l.isEmpty { deliver([l]) }
    }

    private func deliver(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        let f = onLine
        Task { @MainActor in lines.forEach(f) }
    }
}

/// Starts a process in its own session with output to a log file; it survives the caller quitting.
enum Spawner {
    static func detached(_ args: [String], log: String, environment: [String: String] = [:], cwd: String? = nil) throws -> pid_t {
        var fa: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fa)
        defer { posix_spawn_file_actions_destroy(&fa) }
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fa, 1, log, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&fa, 1, 2)
        if let c = cwd { posix_spawn_file_actions_addchdir(&fa, c) }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        var env = ProcessInfo.processInfo.environment
        env.merge(environment) { $1 }
        env["VMAC_SCOPE"] = nil
        let cenv = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { cenv.forEach { free($0) } }
        let cargs = args.map { strdup($0) } + [nil]
        defer { cargs.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, args[0], &fa, &attr, cargs, cenv)
        guard rc == 0 else { throw VMacError(.io, "couldn't start \(args[0]): \(String(cString: strerror(rc)))") }
        return pid
    }
}
