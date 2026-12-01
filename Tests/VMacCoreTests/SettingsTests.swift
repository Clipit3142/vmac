import Foundation
import Testing
@testable import VMacCore

/// The rules the settings window and `vmac config set` share (PLAN.md §12a).
@Suite struct ConfigRulesTests {
    /// An 8-core, 8 GB host like the one vmac was built on, with one screen.
    static let host = HostInfo(totalCores: 8, performanceCores: 4, memory: .gib(8), osVersion: .init(majorVersion: 27, minorVersion: 2, patchVersion: 0),
                               largestScreen: (3420, 2224), vzMaxCPU: 64, vzMaxMemory: .gib(8))
    static let caps = Caps(host: host)

    @Test func changedKeysAreLeafPaths() {
        let a = VMConfig(name: "x")
        var b = a
        b.cpu = 6
        b.display.ppi = 100
        b.region.languages = ["it", "en-US"]
        #expect(ConfigRules.changedKeys(a, b) == ["cpu", "display.ppi", "region.languages"])
        #expect(ConfigRules.changedKeys(a, a).isEmpty)
    }

    @Test func createOnlyFieldsAreRejected() {
        let a = VMConfig(name: "x")
        var b = a
        b.user.sudoNoPassword = true
        b.storage.boot.size = .gib(128)
        let c = ConfigRules.validate(b, against: a, caps: Self.caps)
        #expect(c.errors.map(\.resource).sorted() == ["config", "disk"])
        #expect(throws: VMacError.self) { try ConfigRules.guardEditable("user.username") }
        #expect(throws: VMacError.self) { try ConfigRules.guardEditable("storage.data.0.size") }
        #expect(throws: VMacError.self) { try ConfigRules.guardEditable("storage.data.0.path") }
        #expect(throws: Never.self) { try ConfigRules.guardEditable("display.width") }
    }

    @Test func capsAndOverrides() {
        let a = VMConfig(name: "x")
        var b = a
        b.cpu = 8          // over the soft cap (7), within the hard limit (8)
        b.memory = .gib(7) // over the soft cap (6)
        var c = ConfigRules.validate(b, against: a, caps: Self.caps)
        #expect(c.errors.count == 2 && c.errors.allSatisfy(\.overridable))
        b.overrides.cpu = true
        b.overrides.memory = true
        c = ConfigRules.validate(b, against: a, caps: Self.caps)
        #expect(c.ok && c.warnings.count == 2)
        b.cpu = 9          // hard limit: no override helps
        #expect(!ConfigRules.validate(b, against: a, caps: Self.caps).ok)
    }

    @Test func otherChecks() {
        let a = VMConfig(name: "x")
        var b = a
        b.network.mac = "nope"
        b.display.width = 320
        b.shares = [ShareSpec(host: "/tmp", name: "t"), ShareSpec(host: "/tmp", name: "t")]
        let msgs = ConfigRules.validate(b, against: a, caps: Self.caps).errors.map(\.message).joined(separator: "\n")
        #expect(msgs.contains("MAC address") && msgs.contains("640×480") && msgs.contains("two shared folders"))
        b = a
        b.network.mac = "52:54:00:12:34:56"
        #expect(ConfigRules.validate(b, against: a, caps: Self.caps).ok)
    }

    @Test func whenChangesApply() {
        #expect(ConfigRules.applies("cpu") == .nextStart)
        #expect(ConfigRules.applies("display.width") == .nextStart)
        #expect(ConfigRules.applies("region.locale") == .guestSetup)
        #expect(ConfigRules.applies("performance.leanGuest") == .guestSetup)
        #expect(ConfigRules.applies("performance.stopAction") == .now)
        #expect(ConfigRules.applies("user.fullName") == .create)
        let notes = ConfigRules.notes(changed: ["cpu", "region.units"], running: true, suspended: false)
        #expect(notes.count == 2 && notes[0].contains("cpu"))
        #expect(ConfigRules.notes(changed: ["memory"], running: false, suspended: true).first?.contains("suspended") == true)
        #expect(ConfigRules.notes(changed: ["performance.stopAction"], running: true, suspended: false).isEmpty)
    }

    @Test func saveWritesAndKeepsUUID() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vmac-settings-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = VMConfig(name: "x")
        try old.save(to: dir)
        var new = old
        new.uuid = UUID()
        new.audio.output = false
        try ConfigRules.save(new, old: old, bundle: VMBundle(root: dir), caps: Self.caps)
        let back = try VMConfig.load(from: dir)
        #expect(back.uuid == old.uuid && !back.audio.output)
        new.cpu = 1
        #expect(throws: VMacError.self) { try ConfigRules.save(new, old: old, bundle: VMBundle(root: dir), caps: Self.caps) }
    }
}

@Suite struct CreateOptionsTests {
    @Test func minimalArguments() {
        var o = CreateOptions()
        o.name = "dev"; o.parent = "/Users/me/VMs"
        #expect(o.arguments() == ["create", "dev", "--in", "/Users/me/VMs", "--disk", "64G", "--profile", "balanced"])
        #expect(o.arguments(dryRun: true).last == "--dry-run")
    }

    @Test func everyOptionMapsToAFlag() {
        var o = CreateOptions()
        o.name = "bot"; o.parent = "/v"
        o.cpu = 4; o.memory = .gib(6); o.disk = .gib(100); o.display = "1440x900@100"; o.profile = .agent
        o.locale = "it_IT"; o.languages = ["it", "en-US"]; o.timezone = "Europe/Rome"; o.keyboardLayouts = ["Italian"]
        o.units = "metric"; o.hostname = "bot"; o.appearance = "dark"; o.automationDefaults = false
        o.network = .none; o.shares = [ShareSpec(host: "/src", name: "src", readOnly: false)]; o.audio = false
        o.fullName = "Bot"; o.sudoNoPassword = true; o.warmSnapshot = false; o.overrides = ["memory"]; o.keepIPSW = true
        let a = o.arguments().joined(separator: " ")
        for f in ["--cpu 4", "--memory 6G", "--disk 100G", "--display 1440x900@100", "--profile agent", "--locale it_IT",
                  "--language it,en-US", "--timezone Europe/Rome", "--keyboard-layout Italian", "--units metric", "--hostname bot",
                  "--appearance dark", "--no-automation-defaults", "--network none", "--share /src:rw", "--no-audio",
                  "--full-name Bot", "--sudo-nopasswd", "--no-warm-snapshot", "--override memory", "--keep-ipsw"] {
            #expect(a.contains(f), "missing \(f)")
        }
        #expect(!a.contains("password"))
    }
}

@Suite struct RegionCatalogTests {
    @Test func listsComeFromMacOS() {
        #expect(RegionCatalog.locales.contains { $0.id == "en_US" })
        #expect(RegionCatalog.locales.contains { $0.id == "it_IT" })
        #expect(RegionCatalog.languages.contains { $0.id == "en-US" })
        #expect(RegionCatalog.timeZones.first == "auto" && RegionCatalog.timeZones.contains("Europe/Rome"))
        #expect(RegionCatalog.keyboardLayouts.contains("U.S."))
    }
}
