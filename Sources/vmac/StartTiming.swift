import Foundation
import VMacCore

/// Start-up readiness and timing (PLAN.md §12b "Measuring"): `vmac start --wait desktop` blocks until the
/// guest desktop is up; `--timing` also prints how long each phase took and keeps the last runs in
/// .vmac/timings.json so changes can be compared.
enum StartWait: String, CaseIterable {
    case running, ssh, desktop
}

struct StartTimings: Codable {
    struct Run: Codable {
        var date: String               // ISO 8601
        var resumed: Bool
        var phases: [String: Double]   // seconds since `vmac start`
    }
    var runs: [Run] = []

    static func url(_ b: VMBundle) -> URL { b.dotDir.appendingPathComponent("timings.json") }
}

enum StartupTimer {
    /// Waits until `until` is reached; returns the seconds at which each phase completed.
    @MainActor
    static func wait(bundle: VMBundle, cfg: VMConfig, since t0: Date, until: StartWait, timeout: TimeInterval = 300) async throws -> [(String, Double)] {
        var phases: [(String, Double)] = [("running", Date().timeIntervalSince(t0))]
        guard until != .running else { return phases }
        guard cfg.network.mode == .nat else {
            throw VMacError(.usage, "--wait \(until.rawValue) needs SSH (network: nat)")
        }
        let deadline = Date().addingTimeInterval(timeout)
        func poll(_ what: String, _ check: @escaping @Sendable () -> Bool) async throws {
            while !(await Task.detached { check() }.value) {
                guard Date() < deadline else { throw VMacError(.timeout, "timed out waiting for \(what)") }
                guard bundle.runningPID != nil else { throw VMacError(.wrongState, "the VM stopped while starting; see `vmac logs`") }
                try await Task.sleep(for: .milliseconds(250))
            }
            phases.append((what, Date().timeIntervalSince(t0)))
        }
        let mac = cfg.network.mac
        // (No separate "ip" phase: the DHCP lease survives reboots, so the address is known at once.)
        let creds = try Credentials.load(bundle)
        let b = bundle
        let ssh: @Sendable () -> GuestSSH? = {
            GuestNet.ipAddress(forMAC: mac).map { GuestSSH(bundle: b, host: $0, username: creds.username) }
        }
        try await poll("ssh") { (try? ssh()?.run("true"))?.status == 0 }
        guard until == .desktop else { return phases }
        try await poll("desktop") { (try? ssh()?.run("pgrep -x Dock && pgrep -x Finder"))?.status == 0 }
        // Dock and Finder start while the boot progress screen is still up (for ~20 s on a slow disk): also
        // wait until the screen shows the desktop and settles. Best effort; skipped without a screen.
        if cfg.graphics == .metal {
            let left = max(5, Int(deadline.timeIntervalSinceNow * 1000))
            let req = WaitRequest(desktop: true, timeoutMs: min(90_000, left))
            let client = ControlClient(bundle: bundle)
            let settled = await Task.detached { (try? client.post("/v1/screen/wait", req, timeout: 120).check()) != nil }.value
            if settled { phases.append(("settled", Date().timeIntervalSince(t0))) }
        }
        return phases
    }

    static func record(_ bundle: VMBundle, phases: [(String, Double)], resumed: Bool) {
        let url = StartTimings.url(bundle)
        var t = (try? JSONFile.read(StartTimings.self, from: url)) ?? StartTimings()
        t.runs.append(.init(date: ISO8601DateFormatter().string(from: Date()), resumed: resumed, phases: Dictionary(uniqueKeysWithValues: phases)))
        t.runs = Array(t.runs.suffix(20))
        try? JSONFile.write(t, to: url)
    }

    static func print(_ phases: [(String, Double)], resumed: Bool) {
        Swift.print("start timing\(resumed ? " (resumed from suspend)" : ""):")
        var prev = 0.0
        for (name, t) in phases {
            Swift.print("  \(name.padding(toLength: 8, withPad: " ", startingAt: 0)) \(String(format: "%6.1f s", t))  (+\(String(format: "%.1f", t - prev)) s)")
            prev = t
        }
    }
}
