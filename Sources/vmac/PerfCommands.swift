import ArgumentParser
import Foundation
import VMacCore

// `vmac perf …` (PLAN.md §12b "Measuring"): what the VM is set to, how fast it was, what slows it down,
// and a repeatable benchmark so every performance change can be judged before and after.

struct PerfCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "perf",
        abstract: "Performance settings, last measurements, host conditions and suggestions.",
        subcommands: [Show.self, Bench.self, Profiles.self], defaultSubcommand: Show.self)

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show the VM's performance settings, last timings and suggestions.")
        @OptionGroup var globals: Globals

        func run() throws {
            try runSync(json: globals.json) {
                let b = try globals.bundle()
                let report = try PerfReport.make(b)
                if globals.json { Output.json(report); return }
                report.print()
            }
        }
    }

    struct Profiles: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List the performance profiles and what each one sets.")
        @OptionGroup var globals: Globals
        func run() throws {
            let rows = PerfProfile.allCases.compactMap { p -> [String]? in
                guard let v = p.values else { return nil }
                return [p.rawValue, "\(v.display.width)x\(v.display.height)@\(v.display.ppi)", v.audioOutput ? "on" : "off", v.stopAction.rawValue,
                        v.window.rawValue, v.caching.rawValue, p.summary]
            }
            if globals.json {
                Output.json(rows.map { r in Dictionary(uniqueKeysWithValues: zip(["profile", "display", "audio", "stopAction", "window", "caching", "summary"], r)) })
                return
            }
            Output.table(rows, header: ["PROFILE", "DISPLAY", "AUDIO", "STOP", "OPENS", "CACHING", "FOR"])
            print("\nApply with `vmac config set performance.profile=agent` or `vmac create --profile agent`.")
            print("All profiles turn on lean guest; changing any of these settings by hand makes the profile `custom`.")
        }
    }

    struct Bench: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Measure the VM: idle load, command and screenshot latency, suspend/resume and a cold start.",
            discussion: """
            Starts the VM if needed (headless) and leaves it running. Results go to .vmac/bench.json and are
            compared with the previous run. Takes about 4 minutes; --quick skips suspend/resume and the cold start.
            Close other heavy apps first: on an 8 GB Mac, host swapping dominates every number.
            """)
        @Flag(name: .long, help: "Skip suspend/resume and the cold start.") var quick = false
        @Flag(name: .long, help: "Skip the cold start.") var noCold = false
        @Option(name: .long, help: "A note stored with the result, e.g. \"lean guest on\".") var label: String?
        @OptionGroup var globals: Globals

        @MainActor
        func run() async throws {
            try await handle(json: globals.json) {
                let b = try globals.bundle()
                let r = try await PerfBench(bundle: b, quiet: globals.json).run(quick: quick, cold: !quick && !noCold, label: label)
                if globals.json { Output.json(r) } else { PerfBench.printComparison(r, previous: BenchHistory.load(b).runs.dropLast().last) }
            }
        }
    }
}

// MARK: report

struct PerfReport: Encodable {
    var name: String
    var profile: String
    var settings: [String: String]
    var bootDisk: String
    var lastColdStart: Double?
    var lastResume: Double?
    var lastBench: BenchRun?
    var host: HostLoad
    var suggestions: [String]

    static func make(_ b: VMBundle) throws -> PerfReport {
        let c = try b.loadConfig()
        let drives = DriveScanner.scan(bench: StoragePool.load().bench)
        let p = c.performance
        var settings: [String: String] = [
            "stopAction": p.stopAction.rawValue, "window": c.window.default.rawValue, "leanGuest": "\(p.leanGuest)",
            "warmSnapshot": "\(p.warmSnapshot)", "headlessFrames": p.headlessFrames.rawValue, "stateDrive": p.stateDrive,
            "display": "\(c.display.width)x\(c.display.height)@\(c.display.ppi)", "audio": c.audio.output ? "on" : "off",
            "caching": c.storage.caching.rawValue, "sync": c.storage.sync.rawValue, "cpu": "\(c.cpu)", "memory": "\(c.memory)",
        ]
        if !c.guest.automationDefaults { settings["animations"] = "on (automation defaults off)" }

        let bootURL = try? b.resolve(c.storage.boot, drives: drives)
        let bootDrive = bootURL.flatMap { DriveScanner.drive(containing: $0, in: drives) }
        let bootDesc = bootDrive.map { "\($0.name) (\($0.kindLabel), score \($0.score))" } ?? "missing drive \(c.storage.boot.drive)"

        let timings = (try? JSONFile.read(StartTimings.self, from: StartTimings.url(b)))?.runs ?? []
        let cold = timings.last { !$0.resumed }.flatMap { $0.phases["settled"] ?? $0.phases["desktop"] }
        let resume = timings.last { $0.resumed }.flatMap { $0.phases["settled"] ?? $0.phases["desktop"] ?? $0.phases["ssh"] }
        let host = HostLoad.current()

        var tips: [String] = host.warnings
        // S1: the boot disk on a faster drive.
        if let cur = bootDrive, let url = bootURL {
            let used = DiskMover.allocated(url)
            let pool = StoragePool.load()
            let faster = drives.filter { pool.contains($0) && $0.score > cur.score && $0.eligibility(overrides: c.overrides) == .vmDisks }
                .sorted { $0.score > $1.score }
            if let best = faster.first {
                let usable = best.usable
                if usable.bytes > used.bytes + (4 << 30) {
                    tips.append("move the boot disk to \(best.name) (\(best.kindLabel)): much faster disk I/O. `vmac disk move \(best.name)` (needs \(used), \(usable) usable)")
                } else {
                    tips.append("\(best.name) is faster than \(cur.name), but the boot disk (\(used) used) doesn't fit in its \(usable) usable space; freeing space there and running `vmac disk move \(best.name)` would speed up disk I/O the most")
                }
            }
        }
        if p.stopAction == .shutdown, let t = cold, t > 25 {
            tips.append("cold starts take \(Int(t)) s: `vmac config set performance.stopAction=suspend` makes `vmac stop` suspend, and `vmac start` resume in about half the time with apps still open")
        }
        if host.pressure != "normal" || host.swapUsed.bytes >= 2 << 30 {
            let floor = c.memory > .gib(4) ? "; `vmac config set memory=4G` (the macOS guest minimum) frees \(c.memory - .gib(4))" : ""
            tips.append("the host is short of memory and swapping, which slows every VM operation: quit other apps\(floor)")
        }
        if !p.leanGuest { tips.append("`vmac config set performance.leanGuest=true` then `vmac config apply` turns off background services the VM doesn't need") }
        let hostInfo = HostInfo.current()
        if c.cpu > hostInfo.performanceCores {
            tips.append("\(c.cpu) CPUs is more than this Mac's \(hostInfo.performanceCores) performance cores; the extra ones run on slower efficiency cores")
        }
        if c.window.default == .headless, c.audio.output {
            tips.append("this VM runs headless: `vmac config set audio.output=false` saves a little CPU")
        }
        return PerfReport(name: c.name, profile: (c.matchingProfile ?? .custom).rawValue, settings: settings, bootDisk: bootDesc,
                          lastColdStart: cold, lastResume: resume, lastBench: BenchHistory.load(b).runs.last, host: host, suggestions: tips)
    }

    func print() {
        Swift.print("\(name)  profile: \(profile)")
        let order = ["cpu", "memory", "display", "audio", "window", "stopAction", "leanGuest", "warmSnapshot", "headlessFrames",
                     "caching", "sync", "stateDrive", "animations"]
        for k in order { if let v = settings[k] { Swift.print("  \(k.padding(toLength: 15, withPad: " ", startingAt: 0)) \(v)") } }
        Swift.print("  boot disk       \(bootDisk)")
        Swift.print("last measured")
        Swift.print("  cold start      " + (lastColdStart.map { String(format: "%.1f s to desktop", $0) } ?? "– (run `vmac start --timing` or `vmac perf bench`)"))
        Swift.print("  resume          " + (lastResume.map { String(format: "%.1f s", $0) } ?? "–"))
        if let r = lastBench { Swift.print("  last bench      \(r.date)\(r.label.map { " (\($0))" } ?? "")") }
        Swift.print("host")
        Swift.print("  memory          \(host.memoryFreePercent.map { "\($0)% free" } ?? "?"), pressure \(host.pressure), swap \(host.swapUsed) of \(host.swapTotal)")
        Swift.print("  power           \(host.lowPowerMode ? "Low Power Mode" : "normal"), thermal \(host.thermal)")
        if suggestions.isEmpty { Swift.print("no suggestions") } else {
            Swift.print("suggestions")
            suggestions.forEach { Swift.print("  • \($0)") }
        }
    }
}

// MARK: bench

struct BenchRun: Codable {
    var date: String
    var label: String?
    var profile: String
    var host: HostLoad
    var metrics: [String: Double]     // see PerfBench.metricOrder
}

struct BenchHistory: Codable {
    var runs: [BenchRun] = []
    static func url(_ b: VMBundle) -> URL { b.dotDir.appendingPathComponent("bench.json") }
    static func load(_ b: VMBundle) -> BenchHistory { (try? JSONFile.read(BenchHistory.self, from: url(b))) ?? BenchHistory() }
    static func append(_ r: BenchRun, to b: VMBundle) {
        var h = load(b)
        h.runs.append(r)
        h.runs = Array(h.runs.suffix(30))
        try? JSONFile.write(h, to: url(b))
    }
}

@MainActor
struct PerfBench {
    let bundle: VMBundle
    let quiet: Bool

    /// Metric keys, display labels and units, in print order. Lower is better for all of them.
    static let metricOrder: [(String, String, String)] = [
        ("coldStartDesktop", "cold start → desktop", "s"),
        ("coldStartSSH", "cold start → ssh", "s"),
        ("idleVMCPU", "idle CPU, VM", "%"),
        ("idleHostCPU", "idle CPU, vmac host", "%"),
        ("guestLoad", "guest load average (1 min)", ""),
        ("vmResident", "VM process memory", "MB"),
        ("execMedian", "exec latency, median", "ms"),
        ("execP90", "exec latency, p90", "ms"),
        ("screenshotMedian", "screenshot (1280 jpeg), median", "ms"),
        ("ocrMedian", "screen text (OCR), median", "ms"),
        ("suspend", "suspend", "s"),
        ("stateFile", "saved state size", "MB"),
        ("resumeDesktop", "resume → desktop", "s"),
        ("shutdown", "shutdown", "s"),
    ]

    func note(_ s: String) { if !quiet { Output.err(s) } }

    func run(quick: Bool, cold: Bool, label: String?) async throws -> BenchRun {
        let cfg = try bundle.loadConfig()
        var m: [String: Double] = [:]

        if bundle.runningPID == nil {
            if bundle.hasSavedState {
                note("resuming \(cfg.name) to start the benchmark…")
                try await start(cfg)
            } else {
                note("cold start…")
                let p = try await start(cfg)
                record(p, into: &m, prefix: "coldStart")
            }
        }

        note("letting the guest go idle (30 s)…")
        try await Task.sleep(for: .seconds(30))
        note("measuring idle load (20 s)…")
        let idle = try await idleLoad(seconds: 20)
        m.merge(idle) { $1 }

        note("exec latency (20×)…")
        let (ssh, _, _) = try guestSSH(bundle)
        _ = try? ssh.run("true")   // opens the shared connection, like any second command would find it
        var execs: [Double] = []
        for _ in 0..<20 {
            let t = Date()
            _ = await Task.detached { try? ssh.run("true") }.value
            execs.append(Date().timeIntervalSince(t) * 1000)
        }
        m["execMedian"] = Self.percentile(execs, 0.5)
        m["execP90"] = Self.percentile(execs, 0.9)

        if cfg.graphics == .metal {
            note("screenshot and OCR latency…")
            let client = ControlClient(bundle: bundle)
            var shots: [Double] = []
            for _ in 0..<10 {
                let t = Date()
                _ = try await Task.detached { try client.get("/v1/screen?maxWidth=1280&format=jpeg", timeout: 30).check() }.value
                shots.append(Date().timeIntervalSince(t) * 1000)
            }
            m["screenshotMedian"] = Self.percentile(shots, 0.5)
            var ocr: [Double] = []
            for _ in 0..<3 {
                let t = Date()
                _ = try await Task.detached { try client.get("/v1/screen/text", timeout: 60).check() }.value
                ocr.append(Date().timeIntervalSince(t) * 1000)
            }
            m["ocrMedian"] = Self.percentile(ocr, 0.5)
        }

        if !quick {
            note("suspend…")
            var t = Date()
            _ = try PowerControl.request(bundle, .suspend, fallbackSignal: SIGUSR2)
            guard await PowerControl.waitForExit(bundle, timeout: 300) else { throw VMacError(.timeout, "suspend didn't finish in 5 min") }
            m["suspend"] = Date().timeIntervalSince(t)
            if let a = try? FileManager.default.attributesOfItem(atPath: bundle.stateURL.path), let size = a[.size] as? UInt64 {
                m["stateFile"] = Double(size) / 1_048_576
            }
            note("resume…")
            let p = try await start(cfg)
            m["resumeDesktop"] = p.last { $0.0 == "settled" || $0.0 == "desktop" }?.1

            if cold {
                note("shutdown…")
                t = Date()
                try await PowerControl.stop(bundle, name: cfg.name, force: false, timeout: 150, quiet: true)
                m["shutdown"] = Date().timeIntervalSince(t)
                note("cold start…")
                let p = try await start(cfg)
                record(p, into: &m, prefix: "coldStart")
            }
        }

        let run = BenchRun(date: ISO8601DateFormatter().string(from: Date()), label: label,
                           profile: (cfg.matchingProfile ?? .custom).rawValue, host: HostLoad.current(), metrics: m)
        BenchHistory.append(run, to: bundle)
        return run
    }

    /// Starts headless (resuming if there's a saved state) and waits for a settled desktop.
    @discardableResult
    func start(_ cfg: VMConfig) async throws -> [(String, Double)] {
        let t0 = Date()
        let resumed = bundle.hasSavedState
        try await HostLauncher.launch(bundle: bundle, name: cfg.name, mode: .headless, recovery: false, json: true, quiet: true)
        let phases = try await StartupTimer.wait(bundle: bundle, cfg: cfg, since: t0, until: .desktop)
        StartupTimer.record(bundle, phases: phases, resumed: resumed)
        return phases
    }

    func record(_ phases: [(String, Double)], into m: inout [String: Double], prefix: String) {
        if let s = phases.first(where: { $0.0 == "ssh" })?.1 { m[prefix + "SSH"] = s }
        if let d = phases.last(where: { $0.0 == "settled" || $0.0 == "desktop" })?.1 { m[prefix + "Desktop"] = d }
    }

    /// CPU use of the VM's processes over a quiet period, plus the guest's own load average.
    func idleLoad(seconds: Int) async throws -> [String: Double] {
        let vms = ProcessCPU.virtualMachinePIDs()
        let host = bundle.runningPID
        // With two VMs running we can't tell which XPC process is ours: take the busier one's share as ours.
        let v0 = vms.compactMap(ProcessCPU.seconds).reduce(0, +)
        let h0 = host.flatMap(ProcessCPU.seconds) ?? 0
        let t0 = Date()
        try await Task.sleep(for: .seconds(seconds))
        let dt = Date().timeIntervalSince(t0)
        let v1 = vms.compactMap(ProcessCPU.seconds).reduce(0, +)
        let h1 = host.flatMap(ProcessCPU.seconds) ?? 0
        var m: [String: Double] = ["idleVMCPU": (v1 - v0) / dt * 100, "idleHostCPU": (h1 - h0) / dt * 100]
        if let rss = vms.compactMap(ProcessCPU.resident).max() { m["vmResident"] = Double(rss.bytes) / 1_048_576 }
        if let (ssh, _, _) = try? guestSSH(bundle),
           let out = await Task.detached(operation: { try? ssh.run("sysctl -n vm.loadavg") }).value?.stdout {
            // "{ 0.52 0.61 0.70 }"
            let nums = out.split(whereSeparator: { " {}\n".contains($0) }).compactMap { Double($0) }
            if let one = nums.first { m["guestLoad"] = one }
        }
        return m
    }

    static func percentile(_ xs: [Double], _ p: Double) -> Double {
        guard !xs.isEmpty else { return 0 }
        let s = xs.sorted()
        return s[min(s.count - 1, Int((Double(s.count - 1) * p).rounded()))]
    }

    static func format(_ v: Double, _ unit: String) -> String {
        switch unit {
        case "s": String(format: "%.1f s", v)
        case "ms": String(format: "%.0f ms", v)
        case "%": String(format: "%.1f%%", v)
        case "MB": String(format: "%.0f MB", v)
        default: String(format: "%.2f", v)
        }
    }

    static func printComparison(_ r: BenchRun, previous: BenchRun?) {
        print("bench \(r.date)\(r.label.map { " (\($0))" } ?? "")  profile \(r.profile)")
        if let p = previous { print("compared with \(p.date)\(p.label.map { " (\($0))" } ?? "")") }
        for (key, name, unit) in metricOrder {
            guard let v = r.metrics[key] else { continue }
            var line = "  \(name.padding(toLength: 32, withPad: " ", startingAt: 0)) \(format(v, unit).padding(toLength: 9, withPad: " ", startingAt: 0))"
            if let old = previous?.metrics[key], old > 0 {
                let pct = (v - old) / old * 100
                line += "  was \(format(old, unit))" + (abs(pct) >= 5 ? String(format: " (%+.0f%%)", pct) : "")
            }
            print(line)
        }
        print("  host: \(r.host.memoryFreePercent.map { "\($0)% memory free" } ?? "?"), swap \(r.host.swapUsed), pressure \(r.host.pressure)")
        r.host.warnings.forEach { print("  ⚠︎ \($0)") }
    }
}
