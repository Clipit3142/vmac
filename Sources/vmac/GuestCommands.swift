import ArgumentParser
import Foundation
import VMacCore

/// Resolves a running VM's SSH endpoint (a vsock guest agent may replace this later, PLAN.md §12b B4).
func guestSSH(_ globals: Globals) throws -> (GuestSSH, Credentials, VMConfig) {
    try guestSSH(try globals.bundle())
}

func guestSSH(_ b: VMBundle) throws -> (GuestSSH, Credentials, VMConfig) {
    let c = try b.loadConfig()
    guard b.runningPID != nil else { throw VMacError(.wrongState, "\(c.name) isn't running", hint: "vmac start --vm \(b.root.path)") }
    guard c.network.mode == .nat else { throw VMacError(.guestUnreachable, "network mode \(c.network.mode.rawValue): no SSH (vmac-agent support comes later)") }
    guard let ip = GuestNet.ipAddress(forMAC: c.network.mac) else {
        throw VMacError(.guestUnreachable, "\(c.name) has no IP address yet", hint: "it may still be booting; try again in a few seconds")
    }
    let creds = try Credentials.load(b)
    return (GuestSSH(bundle: b, host: ip, username: creds.username), creds, c)
}

struct Exec: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Run a command inside the VM and print its output.",
        discussion: """
        Examples: vmac exec -- sw_vers
                  vmac exec --gui -- open -a TextEdit      (GUI apps need the desktop session)
        """
    )
    @Flag(name: .long, help: "Run as root (uses the admin password from credentials.json).") var root = false
    @Flag(name: .long, help: "Run inside the logged-in desktop session (needed to launch apps or use the GUI).") var gui = false
    @OptionGroup var globals: Globals
    @Argument(parsing: .captureForPassthrough, help: "Command to run (after --).") var command: [String] = []

    func run() throws {
        try runSync(json: globals.json) {
            let argv = command.first == "--" ? Array(command.dropFirst()) : command
            guard !argv.isEmpty else { throw VMacError(.usage, "nothing to run; usage: vmac exec -- <command> [args…]") }
            let (ssh, creds, _) = try guestSSH(globals)
            let line = argv.map(Self.shellQuote).joined(separator: " ")
            let r = try Self.run(line, ssh: ssh, creds: creds, gui: gui, root: root)
            if globals.json {
                Output.json(["exit": "\(r.status)", "stdout": r.stdout, "stderr": r.stderr])
            } else {
                FileHandle.standardOutput.write(Data(r.stdout.utf8))
                FileHandle.standardError.write(Data(r.stderr.utf8))
            }
            if r.status != 0 { throw ExitCode(r.status) }
        }
    }

    /// Runs a shell command line in the guest: as the user, as root, and/or in the desktop session.
    static func run(_ line: String, ssh: GuestSSH, creds: Credentials, gui: Bool, root: Bool, timeout: TimeInterval? = nil) throws -> Shell.Result {
        let pw = Data((creds.password + "\n").utf8)
        if gui {
            // launchctl asuser puts the command in the user's login session (window server, pasteboard,
            // LaunchServices); it needs root, then drops back to the user unless root was asked for.
            let inner = root ? "/bin/sh -c \(shellQuote(line))" : "sudo -u \"$(id -un)\" /bin/sh -c \(shellQuote(line))"
            return try ssh.run("sudo -S -p '' launchctl asuser \"$(id -u)\" \(inner)", input: pw, timeout: timeout)
        } else if root {
            return try ssh.run("sudo -S -p '' /bin/sh -c \(shellQuote(line))", input: pw, timeout: timeout)
        }
        return try ssh.run(line, timeout: timeout)
    }

    static func shellQuote(_ s: String) -> String {
        if !s.isEmpty, s.allSatisfy({ $0.isLetter || $0.isNumber || "-_./=:,@%+".contains($0) }) { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

struct SSH: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Open an interactive shell in the VM.")
    @OptionGroup var globals: Globals

    func run() throws {
        try runSync(json: globals.json) {
            let (ssh, _, _) = try guestSSH(globals)
            let args = ["/usr/bin/ssh", "-o", "StrictHostKeyChecking=accept-new",
                        "-o", "UserKnownHostsFile=\(ssh.bundle.sshDir.appendingPathComponent("known_hosts").path)",
                        "-o", "IdentitiesOnly=yes", "-i", ssh.bundle.sshKeyURL.path, "\(ssh.username)@\(ssh.host)"]
            let cargs = args.map { strdup($0) } + [nil]
            execv(args[0], cargs)
            throw VMacError(.io, "couldn't run ssh: \(String(cString: strerror(errno)))")
        }
    }
}
