import Foundation
import Testing
@testable import VMacCore

@Suite struct UnitsTests {
    @Test(arguments: [("4G", 4 << 30), ("4096M", 4 << 30), ("80GB", 80 << 30), ("1.5T", 3 << 39), ("512", 512), ("2gib", 2 << 30)])
    func parsesSizes(input: String, bytes: Int) {
        #expect(ByteSize(parsing: input)?.bytes == UInt64(bytes))
    }

    @Test(arguments: ["", "G", "4X", "-1G", "four"])
    func rejectsBadSizes(input: String) { #expect(ByteSize(parsing: input) == nil) }

    @Test func formatsSizes() {
        #expect(ByteSize.gib(4).description == "4G")
        #expect(ByteSize(bytes: 1536 << 20).description == "1.5G")
        #expect(ByteSize(bytes: 100).description == "100B")
    }

    @Test func sizeRoundTripsThroughJSON() throws {
        let data = try JSONEncoder().encode(ByteSize.gib(64))
        #expect(String(decoding: data, as: UTF8.self) == "\"64G\"")
        #expect(try JSONDecoder().decode(ByteSize.self, from: data) == .gib(64))
    }

    @Test func parsesResolutions() {
        #expect(Resolution(parsing: "1920x1080") == Resolution(width: 1920, height: 1080))
        #expect(Resolution(parsing: "2560x1600@144")?.ppi == 144)
        #expect(Resolution(parsing: "native")?.isNative == true)
        #expect(Resolution(parsing: "1920") == nil)
        #expect(Resolution(parsing: "0x10") == nil)
    }
}

@Suite struct ConfigTests {
    @Test func minimalConfigGetsDefaults() throws {
        let cfg = try JSONDecoder().decode(VMConfig.self, from: Data(#"{"name":"dev","memory":"6G"}"#.utf8))
        #expect(cfg.name == "dev")
        #expect(cfg.memory == .gib(6))
        #expect(cfg.cpu == 4)
        #expect(cfg.user.username == "admin")
        #expect(cfg.user.sudoNoPassword == false)
        #expect(cfg.network.mode == .vmac)
        #expect(cfg.storage.boot.size == .gib(64))
    }

    @Test func partialSectionsGetDefaults() throws {
        let cfg = try JSONDecoder().decode(VMConfig.self, from: Data(#"{"name":"d","audio":{"input":true},"window":{},"guest":{"appearance":"dark"}}"#.utf8))
        #expect(cfg.audio.output == true && cfg.audio.input == true)
        #expect(cfg.window.inputMode == .shared)
        #expect(cfg.guest.appearance == "dark" && cfg.guest.automationDefaults)
    }

    @Test func roundTrips() throws {
        var cfg = VMConfig(name: "x")
        cfg.storage.data = [DiskSpec(size: .gib(100), drive: "ed256gb", label: "VMac Data")]
        cfg.overrides.memory = true
        let back = try JSONDecoder().decode(VMConfig.self, from: JSONEncoder().encode(cfg))
        #expect(back == cfg)
    }

    @Test func overridesValidateKeys() throws {
        var o = Overrides()
        try o.enable("memory")
        try o.enable("disk")
        #expect(o.enabled == ["memory", "disk"])
        #expect(throws: VMacError.self) { try o.enable("gpu") }
    }
}

@Suite struct CapsTests {
    // An 8-core / 8 GB Mac with one 2560x1600 screen, like the dev machine.
    let host = HostInfo(totalCores: 8, performanceCores: 4, memory: .gib(8),
                        osVersion: .init(majorVersion: 27, minorVersion: 2, patchVersion: 1),
                        largestScreen: (2560, 1600), vzMaxCPU: 64, vzMaxMemory: .gib(8))

    @Test func softCaps() {
        let caps = Caps(host: host)
        #expect(caps.softMaxCPU == 7)
        #expect(caps.softMaxMemory == .gib(6))
        #expect(caps.defaultCPU == 4)
        #expect(caps.defaultMemory == .gib(4))
    }

    @Test func memoryAboveSoftCapNeedsOverride() {
        let caps = Caps(host: host)
        let r = caps.check(cpu: 4, memory: .gib(7), display: .init(), overrides: .init())
        #expect(r.errors.map(\.resource) == ["memory"])
        #expect(r.errors.first?.overridable == true)
        var o = Overrides(); o.memory = true
        let r2 = caps.check(cpu: 4, memory: .gib(7), display: .init(), overrides: o)
        #expect(r2.errors.isEmpty)
        #expect(!r2.warnings.isEmpty)
    }

    @Test func hardLimitsIgnoreOverrides() {
        var o = Overrides(); o.memory = true; o.cpu = true
        let r = Caps(host: host).check(cpu: 9, memory: .gib(9), display: .init(), overrides: o)
        #expect(Set(r.errors.map(\.resource)) == ["cpu", "memory"])
        #expect(r.errors.allSatisfy { !$0.overridable })
    }

    @Test func runningVMsReduceMemory() {
        let caps = Caps(host: host, memoryInUse: .gib(4))
        #expect(caps.softMaxMemory == .gib(2))
        #expect(!caps.check(cpu: 2, memory: .gib(4), display: .init(), overrides: .init()).errors.isEmpty)
    }

    @Test func displayCappedToScreen() {
        var d = DisplaySpec(); d.width = 5120; d.height = 2880
        #expect(Caps(host: host).check(cpu: 4, memory: .gib(4), display: d, overrides: .init()).errors.map(\.resource) == ["display"])
    }
}

@Suite struct PlacementTests {
    func drive(_ name: String, internal isInt: Bool, free: Int, total: Int = 500, score: Int? = nil, fs: String = "apfs") -> Drive {
        var d = Drive(name: name, mountPath: isInt ? "/" : "/Volumes/\(name)", volumeUUID: "UUID-\(name)",
                      isInternal: isInt, isRemovable: !isInt, isReadOnly: false, isLocal: true, fileSystem: fs,
                      busProtocol: isInt ? "Apple Fabric" : "USB", medium: isInt ? .ssd : .unknown, mediaName: nil,
                      total: .gib(UInt64(total)), available: .gib(UInt64(free)), ownersEnabled: isInt, bench: nil)
        if let s = score { d.bench = BenchResult(seqWriteMBps: 0, seqReadMBps: 0, randomReadIOPS: Double(s * 10), measuredAt: Date()) }
        return d
    }

    @Test func reserveIsLargerOf10GOr5Percent() {
        #expect(drive("a", internal: false, free: 100, total: 100).reserve == .gib(10))
        #expect(drive("a", internal: false, free: 100, total: 1000).reserve == ByteSize(bytes: (1000 << 30) / 20))
    }

    @Test func bootGoesOnFastestDriveThatFits() throws {
        let internalSSD = drive("Macintosh HD", internal: true, free: 27)   // 17G usable
        let usb = drive("ed256gb", internal: false, free: 208, total: 233) // 198G usable
        let p = try Placer.plan(requested: .gib(64), explicitData: [], ipswNeeded: nil,
                                candidates: [internalSSD, usb], allDrives: [internalSSD, usb], overrides: .init())
        #expect(p.boot.drive.name == "ed256gb")
        #expect(p.data.isEmpty)
    }

    @Test func overflowBecomesDataDisks() throws {
        let fast = drive("fast", internal: true, free: 110, total: 120)  // reserve 10G → 100G usable
        let slow = drive("slow", internal: false, free: 210, total: 220) // reserve 11G → 199G usable
        let p = try Placer.plan(requested: .gib(250), explicitData: [], ipswNeeded: nil,
                                candidates: [fast, slow], allDrives: [fast, slow], overrides: .init())
        #expect(p.boot.drive.name == "fast")
        #expect(p.boot.size == .gib(100))
        #expect(p.data.count == 1)
        #expect(p.data[0].drive.name == "slow")
        #expect(p.data[0].size == .gib(150))
    }

    @Test func tooBigFailsWithoutOverride() {
        let d = drive("only", internal: true, free: 60)
        #expect(throws: VMacError.self) {
            try Placer.plan(requested: .gib(500), explicitData: [], ipswNeeded: nil, candidates: [d], allDrives: [d], overrides: .init())
        }
        var o = Overrides(); o.disk = true
        #expect((try? Placer.plan(requested: .gib(500), explicitData: [], ipswNeeded: nil, candidates: [d], allDrives: [d], overrides: o)) != nil)
    }

    @Test func installerGoesOnSlowestDriveWithRoom() throws {
        let fast = drive("fast", internal: true, free: 300)
        let slow = drive("slow", internal: false, free: 300)
        let p = try Placer.plan(requested: .gib(64), explicitData: [], ipswNeeded: .gib(26),
                                candidates: [fast, slow], allDrives: [fast, slow], overrides: .init())
        #expect(p.ipsw?.drive.name == "slow")
        #expect(p.boot.drive.name == "fast")
    }

    @Test func nonAPFSDrivesHoldOnlyTheInstaller() throws {
        let exfat = drive("stick", internal: false, free: 100, fs: "exfat")
        #expect(exfat.eligibility() != .vmDisks)
        let ssd = drive("ssd", internal: true, free: 200)
        let p = try Placer.plan(requested: .gib(64), explicitData: [], ipswNeeded: .gib(26),
                                candidates: [ssd, exfat], allDrives: [ssd, exfat], overrides: .init())
        #expect(p.ipsw?.drive.name == "stick")
        #expect(p.boot.drive.name == "ssd")
    }

    @Test func drivesSortBySpeedFreeCapacityName() throws {
        let a = drive("Alpha", internal: false, free: 300, total: 400, score: 300)
        let b = drive("beta", internal: false, free: 100, total: 2000, score: 900)
        let c = drive("Gamma", internal: true, free: 200, total: 500)
        #expect(DriveSort.speed.sorted([a, b, c]).map(\.name) == ["Gamma", "beta", "Alpha"])
        #expect(DriveSort.free.sorted([a, b, c]).map(\.name) == ["Alpha", "Gamma", "beta"])
        #expect(DriveSort.capacity.sorted([a, b, c]).map(\.name) == ["beta", "Gamma", "Alpha"])
        #expect(DriveSort.name.sorted([c, b, a]).map(\.name) == ["Alpha", "beta", "Gamma"])
        #expect(try DriveSort.parse("size") == .capacity)
        #expect(throws: VMacError.self) { try DriveSort.parse("color") }
    }

    @Test func vmDriveListRanksAndSkipsMissing() throws {
        let fast = drive("fast", internal: true, free: 300)
        let usb = drive("usb", internal: false, free: 300)
        var s = StorageSpec()
        #expect(StoragePool().ranked(for: s, drives: [usb, fast]).map(\.name) == ["fast", "usb"])   // automatic
        s.drives = [DriveRef(name: "gone", uuid: "UUID-gone"), DriveRef(usb), DriveRef(name: "fast", uuid: nil), DriveRef(usb)]
        #expect(StoragePool().ranked(for: s, drives: [fast, usb]).map(\.name) == ["usb", "fast"])
        // Hand-written names decode as well as objects.
        let decoded = try JSONDecoder().decode(StorageSpec.self, from: Data(#"{"drives": ["usb", {"name": "fast", "uuid": "UUID-fast"}]}"#.utf8))
        #expect(decoded.drives == [DriveRef(name: "usb", uuid: nil), DriveRef(name: "fast", uuid: "UUID-fast")])
        // A renamed drive still matches by UUID.
        var renamed = usb; renamed.name = "renamed"
        #expect(DriveRef(usb).resolve(in: [renamed])?.name == "renamed")
    }

    @Test func removingEveryDriveBlocksStarting() throws {
        let fast = drive("fast", internal: true, free: 300)
        // Older configs: an empty list is automatic, a non-empty one custom.
        let old = try JSONDecoder().decode(StorageSpec.self, from: Data(#"{"drives": []}"#.utf8))
        #expect(!old.customDrives && !old.hasNoDrives)
        #expect(try JSONDecoder().decode(StorageSpec.self, from: Data(#"{"drives": ["fast"]}"#.utf8)).driveMode == .custom)
        // Custom with nothing left: no drives to place on, and the VM may not start.
        var s = StorageSpec()
        s.drives = [DriveRef(fast)]
        s.driveMode = .custom
        s.drives.removeAll()
        #expect(s.hasNoDrives && s.customDrives)
        #expect(StoragePool().ranked(for: s, drives: [fast]).isEmpty)
        #expect(throws: VMacError.self) { try s.requireDrives("dev") }
        let round = try JSONDecoder().decode(StorageSpec.self, from: JSONEncoder().encode(s))
        #expect(round.hasNoDrives)
        // Back to automatic.
        s.customDrives = false
        #expect(!s.hasNoDrives)
        #expect(StoragePool().ranked(for: s, drives: [fast]).map(\.name) == ["fast"])
        try s.requireDrives("dev")
    }

    @Test func placementFollowsTheDriveOrder() throws {
        let fast = drive("fast", internal: true, free: 300)
        let usb = drive("usb", internal: false, free: 120, total: 200)
        let big = drive("big", internal: false, free: 1000, total: 2000)
        // User order: usb first. 64G fits on usb, so the boot disk goes there even though "fast" is faster.
        var p = try Placer.plan(requested: .gib(64), explicitData: [], ipswNeeded: nil,
                                candidates: [usb, fast, big], allDrives: [usb, fast, big], overrides: .init())
        #expect(p.boot.drive.name == "usb")
        // 200G doesn't fit anywhere but big... the first drive with room for all of it wins.
        p = try Placer.plan(requested: .gib(200), explicitData: [], ipswNeeded: nil,
                            candidates: [usb, fast, big], allDrives: [usb, fast, big], overrides: .init())
        #expect(p.boot.drive.name == "fast")
        // 1200G fits nowhere: boot fills the first drive, the rest overflows onto the next ones in order.
        p = try Placer.plan(requested: .gib(1200), explicitData: [], ipswNeeded: nil,
                            candidates: [usb, fast, big], allDrives: [usb, fast, big], overrides: .init())
        #expect(p.boot.drive.name == "usb")
        #expect(p.data.map(\.drive.name) == ["fast", "big"])
    }

    @Test func appleSSDEstimates() {
        let m2 = AppleSSD.estimate(chip: "Apple M2", capacity: .gib(460))
        #expect(m2?.basis == "typical M2 512G")
        #expect(AppleSSD.estimate(chip: "Apple M2", capacity: .gib(228))!.readMBps < 2_000)   // one NAND package
        #expect(AppleSSD.estimate(chip: "Apple M4 Pro", capacity: .gib(931))?.basis == "typical M4 Pro 1T+")
        #expect(AppleSSD.estimate(chip: "Apple M9 Max", capacity: .gib(460))?.basis == "typical M5 Max 512G")   // newer than the table
        #expect(AppleSSD.estimate(chip: "Intel Core i7", capacity: .gib(460)) == nil)
        // An estimate ranks like a measurement; a real measurement wins.
        var d = drive("Macintosh HD", internal: true, free: 300)
        d.estimate = m2
        #expect(d.score == m2!.asBench.score && d.speedLabel.contains("typical M2 512G"))
        d.bench = BenchResult(seqWriteMBps: 1000, seqReadMBps: 3000, randomReadIOPS: 13000, measuredAt: Date())
        #expect(d.speedLabel.hasSuffix("(measured)"))
    }

    @Test func benchmarkOverridesBusGuess() {
        let usb = drive("usb", internal: false, free: 100, score: 2000)
        #expect(usb.score > drive("plain", internal: false, free: 100).score)
    }
}

@Suite struct DiscoveryTests {
    func tempTree() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vmac-test-\(UUID().uuidString)")
        for vm in ["a/vm1", "b/c/vm2"] {
            let dir = root.appendingPathComponent(vm)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try VMConfig(name: dir.lastPathComponent).save(to: dir)
        }
        return root
    }

    @Test func findsVMsBelowOnly() throws {
        let root = try tempTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let d = Discovery(cwd: root, environment: ["VMAC_HOME": root.path])
        #expect(d.findBelow(root).map { $0.root.lastPathComponent }.sorted() == ["vm1", "vm2"])
        // From inside a, only vm1 is visible; nothing above is searched.
        let inA = Discovery(cwd: root.appendingPathComponent("a"), environment: [:])
        #expect(try inA.resolve(nil, environment: [:]).root.lastPathComponent == "vm1")
        let inside = Discovery(cwd: root.appendingPathComponent("a/vm1"), environment: [:])
        #expect(try inside.resolve(nil, environment: [:]).root.lastPathComponent == "vm1")
    }

    @Test func ambiguousWithoutSelector() throws {
        let root = try tempTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let d = Discovery(cwd: root, environment: [:])
        #expect(throws: VMacError.self) { try d.resolve(nil, environment: [:]) }
        #expect(try d.resolve("vm2", environment: [:]).root.lastPathComponent == "vm2")
    }

    @Test func missingPathIsNotANameSearch() throws {
        let root = try tempTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let d = Discovery(cwd: root, environment: [:])
        // "a/vm2" doesn't exist; it must not fall back to finding the VM named vm2 elsewhere.
        #expect(throws: VMacError.self) { try d.resolve("a/vm2", environment: [:]) }
        #expect(throws: VMacError.self) { try d.resolve(root.appendingPathComponent("nope").path, environment: [:]) }
        #expect(try d.resolve("b/c/vm2", environment: [:]).root.lastPathComponent == "vm2")
    }

    @Test func strictScopeBlocksPathsOutside() throws {
        let root = try tempTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = Discovery(cwd: root.appendingPathComponent("a"), environment: ["VMAC_SCOPE": "strict"])
        #expect(throws: VMacError.self) { try agent.resolve(root.appendingPathComponent("b/c/vm2").path, environment: [:]) }
        #expect(try agent.resolve("vm1", environment: [:]).root.lastPathComponent == "vm1")
    }
}

@Suite struct GuestTests {
    @Test func findsIPForMACInLeases() throws {
        let leases = """
        {
        \tname=old
        \tip_address=192.168.64.2
        \thw_address=1,52:54:0:12:34:56
        \tlease=0x1
        }
        {
        \tname=other
        \tip_address=192.168.64.3
        \thw_address=1,aa:bb:cc:dd:ee:ff
        }
        {
        \tname=new
        \tip_address=192.168.64.9
        \thw_address=1,52:54:0:12:34:56
        }
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("leases-\(UUID().uuidString)")
        try leases.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(GuestNet.ipAddress(forMAC: "52:54:00:12:34:56", leasesPath: url.path) == "192.168.64.9")
        #expect(GuestNet.ipAddress(forMAC: "AA:BB:CC:DD:EE:FF", leasesPath: url.path) == "192.168.64.3")
        #expect(GuestNet.ipAddress(forMAC: "11:22:33:44:55:66", leasesPath: url.path) == nil)
    }

    @Test func passwordsAreRandomAndUnambiguous() {
        let a = Credentials.generatePassword(), b = Credentials.generatePassword()
        #expect(a.count == 20 && a != b)
        #expect(!a.contains { "0O1lI".contains($0) })
    }

    @Test func setupScriptQuotesValuesAndHonorsOptIn() {
        var cfg = VMConfig(name: "dev")
        cfg.region.locale = "it_IT"
        cfg.region.hostname = "it's mine"
        let s = GuestSetupScript.make(cfg, hostTimeZone: "Europe/Rome")
        #expect(s.contains("'it_IT'"))
        #expect(s.contains("'it'\\''s mine'"))
        #expect(s.contains("'Europe/Rome'"))
        #expect(!s.contains("NOPASSWD"))
        #expect(s.contains("mdutil -a -i off"))
        cfg.guest.automationDefaults = false
        #expect(!GuestSetupScript.make(cfg).contains("mdutil"))
        cfg.guest.automationDefaults = true
        cfg.user.sudoNoPassword = true
        #expect(GuestSetupScript.make(cfg).contains("NOPASSWD"))
    }
}
