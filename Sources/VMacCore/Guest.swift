import Foundation

/// Reaching the guest over the network: DHCP lease lookup, port probe, SSH.
public enum GuestNet {
    /// Guest IPv4 for a MAC address, from the host's vmnet DHCP server leases.
    public static func ipAddress(forMAC mac: String, leasesPath: String = "/var/db/dhcpd_leases") -> String? {
        guard let text = try? String(contentsOfFile: leasesPath, encoding: .utf8) else { return nil }
        let want = normalizeMAC(mac)
        var ip: String?, hw: String?
        var best: String?
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "{" { ip = nil; hw = nil; continue }
            if line == "}" {
                if let h = hw, normalizeMAC(h) == want, let i = ip { best = i } // later entries are newer
                continue
            }
            if line.hasPrefix("ip_address=") { ip = String(line.dropFirst("ip_address=".count)) }
            if line.hasPrefix("hw_address=") {
                // "1,52:54:0:12:34:56": hardware type, then MAC without leading zeros.
                let v = line.dropFirst("hw_address=".count)
                hw = v.split(separator: ",", maxSplits: 1).last.map(String.init)
            }
        }
        return best
    }

    static func normalizeMAC(_ mac: String) -> String {
        mac.lowercased().split(separator: ":").map { part in
            let v = UInt8(part, radix: 16) ?? 0
            return String(format: "%02x", v)
        }.joined(separator: ":")
    }

    public static func isPortOpen(_ host: String, port: Int, timeoutSeconds: Int = 2) -> Bool {
        (try? Shell.run("/usr/bin/nc", ["-z", "-G", "\(timeoutSeconds)", host, "\(port)"]))?.status == 0
    }

    /// Whether an SSH server greets us through a unix socket (the `network: vmac` router's SSH socket
    /// connects through to the guest's port 22, and closes at once if nothing listens there).
    public static func sshGreets(socketPath: String, timeoutSeconds: Int = 3) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard var addr = try? ControlServer.address(socketPath) else { return false }
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard rc == 0 else { return false }
        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buf = [UInt8](repeating: 0, count: 64)
        let n = read(fd, &buf, buf.count)
        return n >= 4 && Array(buf[0..<4]) == Array("SSH-".utf8)
    }
}

/// SSH to the guest with the per-VM key (or the password, once, to install that key).
public struct GuestSSH: Sendable {
    public var bundle: VMBundle
    public var host: String
    public var username: String
    /// `network: vmac`: the router's unix socket that leads to the guest's port 22 (`host` is then a label).
    public var proxySocket: String?

    public init(bundle: VMBundle, host: String, username: String, proxySocket: String? = nil) {
        self.bundle = bundle; self.host = host; self.username = username; self.proxySocket = proxySocket
    }

    /// How vmac reaches a running VM's SSH: with Apple NAT at the guest's vmnet address, with `network: vmac`
    /// through the router's socket. Nil when neither applies (network none, or no address yet).
    public static func endpoint(_ bundle: VMBundle, _ cfg: VMConfig, username: String) -> GuestSSH? {
        switch cfg.network.mode {
        case .nat:
            return GuestNet.ipAddress(forMAC: cfg.network.mac).map { GuestSSH(bundle: bundle, host: $0, username: username) }
        case .vmac:
            let path = NetRouter.sshSocketPath(for: bundle)
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            return GuestSSH(bundle: bundle, host: "guest", username: username, proxySocket: path)
        case .none, .bridged:
            return nil
        }
    }

    /// Whether the network mode lets vmac use SSH at all.
    public static func supported(_ cfg: VMConfig) -> Bool { cfg.network.mode == .nat || cfg.network.mode == .vmac }

    /// Whether the guest's SSH server answers.
    public func isUp() -> Bool {
        if let p = proxySocket { return GuestNet.sshGreets(socketPath: p) }
        return GuestNet.isPortOpen(host, port: 22)
    }

    var knownHosts: String { bundle.sshDir.appendingPathComponent("known_hosts").path }

    /// Options for an interactive `ssh` (no batch mode, no keepalive cut-off).
    public func interactiveOptions() -> [String] {
        var o = ["-o", "StrictHostKeyChecking=accept-new", "-o", "UserKnownHostsFile=\(knownHosts)",
                 "-o", "IdentitiesOnly=yes", "-i", bundle.sshKeyURL.path]
        if let p = proxySocket { o += proxyOptions(p) }
        return o
    }

    func proxyOptions(_ p: String) -> [String] {
        ["-o", "ProxyCommand=/usr/bin/nc -U '\(p.replacingOccurrences(of: "'", with: "'\\''"))'", "-o", "HostKeyAlias=vmac-guest"]
    }

    func baseOptions() -> [String] {
        var o = ["-o", "StrictHostKeyChecking=accept-new", "-o", "UserKnownHostsFile=\(knownHosts)",
                 "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2", "-o", "LogLevel=ERROR"]
        if let p = proxySocket { o += proxyOptions(p) }
        return o
    }

    /// Connection reuse (PLAN.md §12b R7): the first key-auth command opens a master connection that later
    /// commands ride on for 60 s, saving the SSH handshake on every `vmac exec`. The socket lives in a
    /// private per-user directory (sun_path is short) and is named after the VM's host process, so a fresh
    /// boot never rides on a dead connection to the previous one.
    func reuseOptions() -> [String] {
        let dir = "/tmp/vmac-\(getuid())"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var st = stat()
        guard lstat(dir, &st) == 0, st.st_uid == getuid(), (st.st_mode & S_IFMT) == S_IFDIR, (st.st_mode & 0o077) == 0,
              let pid = bundle.runningPID else { return [] }
        return ["-o", "ControlMaster=auto", "-o", "ControlPath=\(dir)/ssh-\(pid)-%C", "-o", "ControlPersist=60"]
    }

    /// Closes the shared connection (call when the guest goes away).
    public func closeShared() {
        let opts = reuseOptions()
        guard !opts.isEmpty else { return }
        _ = try? Shell.run("/usr/bin/ssh", baseOptions() + opts + ["-O", "exit", "\(username)@\(host)"])
    }

    /// Runs a command with key auth. If ssh itself failed on a shared connection (status 255 with an ssh
    /// connection error and no output, so the command can't have run), drop it and try once more.
    @discardableResult
    public func run(_ command: String, input: Data? = nil, timeout: TimeInterval? = nil) throws -> Shell.Result {
        let opts = reuseOptions()
        let r = try runKey(command, input: input, extra: opts, timeout: timeout)
        guard r.status == 255, !opts.isEmpty, r.stdout.isEmpty, Self.isConnectionFailure(r.stderr) else { return r }
        closeShared()
        return try runKey(command, input: input, extra: ["-o", "ControlMaster=no", "-o", "ControlPath=none"], timeout: timeout)
    }

    static func isConnectionFailure(_ stderr: String) -> Bool {
        let markers = ["mux_client", "control socket", "master", "connection closed", "connection reset",
                       "connection timed out", "connection refused", "broken pipe", "timeout, server", "no route to host"]
        let e = stderr.lowercased()
        return markers.contains { e.contains($0) }
    }

    func runKey(_ command: String, input: Data?, extra: [String], timeout: TimeInterval? = nil) throws -> Shell.Result {
        try Shell.run("/usr/bin/ssh", baseOptions() + extra + ["-i", bundle.sshKeyURL.path, "-o", "BatchMode=yes",
                                                              "-o", "IdentitiesOnly=yes", "\(username)@\(host)", command], input: input, timeout: timeout)
    }

    /// Runs a command with password auth via SSH_ASKPASS (no third-party tools). The password is passed
    /// through the environment, never written to disk.
    @discardableResult
    public func runWithPassword(_ command: String, password: String, input: Data? = nil) throws -> Shell.Result {
        let askpass = bundle.sshDir.appendingPathComponent("askpass.sh")
        if !FileManager.default.fileExists(atPath: askpass.path) {
            try "#!/bin/sh\nprintf '%s\\n' \"$VMAC_ASKPASS\"\n".write(to: askpass, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: askpass.path)
        }
        return try Shell.run("/usr/bin/ssh",
                             baseOptions() + ["-o", "ControlMaster=no", "-o", "ControlPath=none",
                                              "-o", "PreferredAuthentications=password,keyboard-interactive",
                                              "-o", "PubkeyAuthentication=no", "-o", "NumberOfPasswordPrompts=1",
                                              "\(username)@\(host)", command],
                             environment: ["SSH_ASKPASS": askpass.path, "SSH_ASKPASS_REQUIRE": "force",
                                           "DISPLAY": ":0", "VMAC_ASKPASS": password],
                             input: input)
    }

    /// Appends the per-VM public key to the guest user's authorized_keys.
    public func installKey(password: String) throws {
        let pub = try Data(contentsOf: bundle.sshKeyURL.appendingPathExtension("pub"))
        let r = try runWithPassword("umask 077; mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys", password: password, input: pub)
        guard r.status == 0 else { throw VMacError(.guestUnreachable, "couldn't install SSH key: \(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))") }
        let check = try run("true")
        guard check.status == 0 else { throw VMacError(.guestUnreachable, "SSH key login failed after install: \(check.stderr)") }
    }

    /// Uploads a script and runs it as root (`sudo -S`, password on stdin).
    public func runAsRoot(script: String, password: String) throws -> Shell.Result {
        let remote = "/tmp/vmac-\(UUID().uuidString.prefix(8)).sh"
        let up = try run("umask 077; cat > \(remote)", input: Data(script.utf8))
        guard up.status == 0 else { throw VMacError(.guestUnreachable, "upload failed: \(up.stderr)") }
        return try run("sudo -S -p '' /bin/bash \(remote); s=$?; rm -f \(remote); exit $s", input: Data((password + "\n").utf8))
    }
}

/// The idempotent first-boot setup script (region + automation defaults, PLAN.md §3.2). Runs as root.
public enum GuestSetupScript {
    public static func make(_ cfg: VMConfig, hostTimeZone: String = TimeZone.current.identifier) -> String {
        let u = cfg.user.username
        let r = cfg.region
        let tz = r.timezone == "auto" ? hostTimeZone : r.timezone
        let host = r.hostname ?? cfg.name
        let localHost = host.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        let metric = r.units.lowercased() != "imperial"
        let weekday = ["sunday": 1, "monday": 2, "tuesday": 3, "wednesday": 4, "thursday": 5, "friday": 6, "saturday": 7][r.firstWeekday.lowercased()] ?? 2

        var s = """
        #!/bin/bash
        # vmac guest setup: generated, idempotent, runs as root. Failures of single settings are not fatal.
        set -u
        U=\(q(u))
        UID_=$(id -u "$U")
        as_user() { launchctl asuser "$UID_" sudo -u "$U" "$@" 2>/dev/null || sudo -u "$U" "$@"; }
        ok() { echo "ok   $*"; }
        try() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$what"; else echo "skip $what"; fi; }

        # Region
        try "locale"        as_user defaults write -g AppleLocale \(q(r.locale))
        try "languages"     as_user defaults write -g AppleLanguages -array \(r.languages.map(q).joined(separator: " "))
        try "units"         as_user defaults write -g AppleMetricUnits -bool \(metric)
        try "measurement"   as_user defaults write -g AppleMeasurementUnits \(q(metric ? "Centimeters" : "Inches"))
        try "temperature"   as_user defaults write -g AppleTemperatureUnit \(q(r.temperature.uppercased().hasPrefix("F") ? "Fahrenheit" : "Celsius"))
        try "24h clock"     as_user defaults write -g AppleICUForce24HourTime -bool \(r.clock24h)
        try "first weekday" as_user defaults write -g AppleFirstWeekday -dict gregorian -int \(weekday)
        try "time zone"     systemsetup -settimezone \(q(tz))
        try "network time"  systemsetup -setusingnetworktime on
        try "computer name" scutil --set ComputerName \(q(host))
        try "local host"    scutil --set LocalHostName \(q(localHost))
        try "host name"     scutil --set HostName \(q(localHost))

        """
        if r.keyboardLayouts != ["U.S."] {
            s += "echo \"skip keyboard layouts \(r.keyboardLayouts.joined(separator: ", ")) (applied by vmac-agent in a later version)\"\n"
        }
        if cfg.guest.appearance.lowercased() == "dark" {
            s += "try \"dark mode\" as_user defaults write -g AppleInterfaceStyle Dark\n"
        } else {
            s += "as_user defaults delete -g AppleInterfaceStyle >/dev/null 2>&1; ok \"light mode\"\n"
        }
        if cfg.guest.automationDefaults {
            s += """

            # Automation-friendly defaults: typed text arrives exactly as sent, screens stay put.
            for k in NSAutomaticSpellingCorrectionEnabled NSAutomaticQuoteSubstitutionEnabled NSAutomaticDashSubstitutionEnabled \\
                     NSAutomaticCapitalizationEnabled NSAutomaticPeriodSubstitutionEnabled NSAutomaticTextCompletionEnabled; do
              as_user defaults write -g "$k" -bool false
            done; ok "autocorrect off"
            try "natural scrolling off" as_user defaults write -g com.apple.swipescrolldirection -bool false
            try "reduce motion"         as_user defaults write com.apple.universalaccess reduceMotion -bool true
            try "reduce transparency"   as_user defaults write com.apple.universalaccess reduceTransparency -bool true
            try "desktop icons hidden"  as_user defaults write com.apple.finder CreateDesktop -bool false
            try "screensaver off"       as_user defaults -currentHost write com.apple.screensaver idleTime -int 0
            try "no sleep"              pmset -a sleep 0 displaysleep 0 disksleep 0
            try "spotlight indexing off" mdutil -a -i off
            try "auto-update off"       defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticDownload -bool false
            try "auto-install off"      defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticallyInstallMacOSUpdates -bool false

            # Animations off (PLAN.md §12b R6): snappier UI and screenshots that settle immediately.
            try "window animations off" as_user defaults write -g NSAutomaticWindowAnimationsEnabled -bool false
            try "fast window resize"    as_user defaults write -g NSWindowResizeTime -float 0.001
            try "smooth scrolling off"  as_user defaults write -g NSScrollAnimationEnabled -bool false
            try "dock launch bounce off" as_user defaults write com.apple.dock launchanim -bool false
            try "fast mission control"  as_user defaults write com.apple.dock expose-animation-duration -float 0.1
            try "finder animations off" as_user defaults write com.apple.finder DisableAllAnimations -bool true

            """
        }
        if cfg.performance.leanGuest {
            s += leanGuest
        }
        if cfg.user.sudoNoPassword {
            s += """

            # Opt-in passwordless sudo
            printf '%s ALL=(ALL) NOPASSWD: ALL\\n' "$U" > /etc/sudoers.d/vmac-\(u)
            chmod 440 /etc/sudoers.d/vmac-\(u)
            if visudo -cf /etc/sudoers.d/vmac-\(u) >/dev/null; then ok "passwordless sudo"; else rm -f /etc/sudoers.d/vmac-\(u); echo "skip passwordless sudo"; fi

            """
        }
        s += """

        as_user killall cfprefsd Finder Dock SystemUIServer >/dev/null 2>&1
        echo done
        """
        return s
    }

    /// Background services a disposable VM doesn't need (PLAN.md §12b B3), as real preference switches.
    /// Checked on a macOS 27.2 guest: `launchctl disable` of Apple's own agents (Siri, media analysis,
    /// suggestions, Apple Intelligence) is undone by launchd with SIP on, even within the same boot, so those
    /// can't be turned off from inside a SIP-protected guest and aren't attempted.
    static let leanGuest = """

    # Lean guest (PLAN.md §12b B3): fewer background jobs eating CPU and disk.
    try "siri off"              as_user defaults write com.apple.assistant.support "Assistant Enabled" -bool false
    try "siri data sharing off" as_user defaults write com.apple.assistant.support "Siri Data Sharing Opt-In Status" -int 2
    try "siri menu off"         as_user defaults write com.apple.Siri StatusMenuVisible -bool false
    try "lookup suggestions off" as_user defaults write com.apple.lookup.shared LookupSuggestionsDisabled -bool true
    try "game center off"       as_user defaults write com.apple.gamed Disabled -bool true
    try "reopen windows off"    as_user defaults write com.apple.loginwindow TALLogoutSavesState -bool false
    try "relaunch apps off"     as_user defaults write com.apple.loginwindow LoginwindowLaunchesRelaunchApps -bool false
    try "app window restore off" as_user defaults write -g NSQuitAlwaysKeepsWindows -bool false
    try "crash dialogs off"     as_user defaults write com.apple.CrashReporter DialogType none
    try "handoff off"           as_user defaults -currentHost write com.apple.coreservices.useractivityd ActivityAdvertisingAllowed -bool false
    try "analytics off"         defaults write "/Library/Application Support/CrashReporter/DiagnosticMessagesHistory.plist" AutoSubmit -bool false
    try "app analytics off"     defaults write "/Library/Application Support/CrashReporter/DiagnosticMessagesHistory.plist" ThirdPartyDataSubmit -bool false
    try "time machine off"      tmutil disable
    try "update checks off"     defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticCheckEnabled -bool false

    """

    /// Single-quotes a value for bash.
    static func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
