import Foundation
import Security

/// credentials.json in the VM folder (D3). Mode 0600; never placed on volumes that ignore ownership.
public struct Credentials: Codable, Sendable {
    public var username: String
    public var password: String
    public var sshPrivateKey: String   // path relative to the VM folder
    public var apiToken: String        // for the optional loopback TCP API

    public static func generatePassword(length: Int = 20) -> String {
        // No look-alike characters (0/O, 1/l/I) so it can be typed from a screen if ever needed.
        let alphabet = Array("abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var bytes = [UInt8](repeating: 0, count: length * 2)
        precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess)
        var out = ""
        var i = 0
        let limit = 256 - (256 % alphabet.count) // rejection sampling: no modulo bias
        while out.count < length {
            if i == bytes.count {
                precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess)
                i = 0
            }
            let b = Int(bytes[i]); i += 1
            if b < limit { out.append(alphabet[b % alphabet.count]) }
        }
        return out
    }

    public static func load(_ bundle: VMBundle) throws -> Credentials {
        do { return try JSONFile.read(Credentials.self, from: bundle.credentialsURL) } catch {
            throw VMacError(.notFound, "cannot read \(bundle.credentialsURL.path)")
        }
    }

    public func save(_ bundle: VMBundle) throws {
        try JSONFile.write(self, to: bundle.credentialsURL, permissions: 0o600)
    }

    /// Creates an ed25519 key pair with ssh-keygen (ships with macOS).
    public static func makeSSHKey(at url: URL, comment: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("pub"))
        let r = try Shell.run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", comment, "-f", url.path])
        guard r.status == 0 else { throw VMacError(.io, "ssh-keygen failed: \(r.stderr)") }
    }
}

/// Thread-safe holder for pipe output read on another thread.
final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func set(_ d: Data) { lock.withLock { data = d } }
    func get() -> Data { lock.withLock { data } }
}

/// Minimal subprocess helper.
public enum Shell {
    public struct Result: Sendable {
        public var status: Int32; public var stdout: String; public var stderr: String
        /// True when `run(timeout:)` had to terminate the process.
        public var timedOut = false
    }

    @discardableResult
    public static func run(_ exe: String, _ args: [String], environment: [String: String]? = nil, input: Data? = nil, timeout: TimeInterval? = nil) throws -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        if let env = environment { p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 } }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        let inPipe = input.map { _ in Pipe() }
        if let ip = inPipe { p.standardInput = ip } else { p.standardInput = FileHandle.nullDevice }
        try p.run()
        nonisolated(unsafe) var timedOut = false
        let killer = DispatchWorkItem { if p.isRunning { timedOut = true; p.terminate() } }
        if let timeout { DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer) }
        defer { killer.cancel() }
        if let ip = inPipe, let data = input { ip.fileHandleForWriting.write(data); try? ip.fileHandleForWriting.close() }
        // Read both pipes concurrently so a chatty child can't deadlock on a full buffer.
        let outBox = DataBox(), errBox = DataBox()
        let group = DispatchGroup()
        group.enter(); DispatchQueue.global().async { outBox.set(out.fileHandleForReading.readDataToEndOfFile()); group.leave() }
        group.enter(); DispatchQueue.global().async { errBox.set(err.fileHandleForReading.readDataToEndOfFile()); group.leave() }
        p.waitUntilExit()
        // After a timeout, don't wait for the pipes: an ssh ControlMaster holds them open until the remote
        // command ends, however long that takes. Output of a timed-out command may be lost.
        if timedOut { _ = group.wait(timeout: .now() + 0.5) } else { group.wait() }
        let outData = outBox.get(), errData = errBox.get()
        return Result(status: p.terminationStatus,
                      stdout: String(decoding: outData, as: UTF8.self),
                      stderr: String(decoding: errData, as: UTF8.self), timedOut: timedOut)
    }
}
