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

/// `vmac config keys` / `config set` checking (ConfigKeys): the catalog must match VMConfig.
@Suite struct ConfigKeysTests {
    /// A config with every optional value filled, so every key vmac.json can hold is encoded.
    static var full: VMConfig {
        var c = VMConfig(name: "x")
        c.macos.version = "27.2"; c.macos.build = "27C1"
        c.storage.boot.label = "Boot"; c.storage.boot.path = "boot.img"; c.storage.boot.volumeUUID = "V"
        c.network.bridgeInterface = "en0"
        c.region.hostname = "box"
        return c
    }

    static func leaves(_ v: Any, _ prefix: String, into out: inout [String]) {
        if let d = v as? [String: Any] {
            for (k, x) in d { leaves(x, prefix.isEmpty ? k : prefix + "." + k, into: &out) }
        } else { out.append(prefix) }
    }

    @Test func catalogCoversEveryKey() throws {
        let obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Self.full)) as! [String: Any]
        var keys: [String] = []
        Self.leaves(obj, "", into: &keys)
        let missing = keys.filter { ConfigKeys.find($0) == nil }.sorted()
        #expect(missing.isEmpty, "add to ConfigKeys.all: \(missing)")
        let stale = ConfigKeys.all.map(\.key).filter { k in !keys.contains { $0 == k } }
        #expect(stale.isEmpty, "no longer in VMConfig: \(stale)")
    }

    @Test func everyChoiceDecodes() throws {
        for c in ConfigKeys.all where c.kind == .choice && c.key != "performance.profile" {
            for choice in c.choices {
                var obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(VMConfig(name: "x"))) as! [String: Any]
                let parts = c.key.split(separator: ".").map(String.init)
                if parts.count == 1 { obj[parts[0]] = choice } else {
                    var inner = obj[parts[0]] as! [String: Any]; inner[parts[1]] = choice; obj[parts[0]] = inner
                }
                #expect(throws: Never.self, "\(c.key)=\(choice)") {
                    try JSONDecoder().decode(VMConfig.self, from: JSONSerialization.data(withJSONObject: obj))
                }
            }
        }
    }

    @Test func checkExplainsBadValues() throws {
        #expect(try ConfigKeys.check("network.mode", "NAT") == "nat")
        #expect(try ConfigKeys.check("audio.output", "on") == "true")
        #expect(try ConfigKeys.check("pointer", "Absolute, trackpad") == "absolute,trackpad")
        #expect(try ConfigKeys.check("memory", "6G") == "6G")
        #expect(try ConfigKeys.check("storage.data.0.label", "x") == "x")
        func message(_ k: String, _ v: String) -> String {
            do { _ = try ConfigKeys.check(k, v); return "" } catch { return "\(error)" }
        }
        #expect(message("network.mode", "bogus").hasPrefix("network.mode must be one of vmac, nat, none or bridged"))
        #expect(message("audio.output", "maybe").hasPrefix("audio.output must be true or false"))
        #expect(message("cpu", "four").hasPrefix("cpu must be a whole number"))
        #expect(message("storage.drives", "a").contains("vmac disk drives"))
        #expect(message("user.username", "bob").contains("fixed"))
        #expect(message("nope", "1").hasPrefix("no setting 'nope'"))
    }

    @Test func suggestsNearKeys() {
        #expect(ConfigKeys.suggestions(for: "mode").contains("network.mode"))
        #expect(ConfigKeys.suggestions(for: "network.mdoe").first == "network.mode")
        #expect(ConfigKeys.suggestions(for: "stopaction") == ["performance.stopAction"])
        #expect(ConfigKeys.suggestions(for: "display").allSatisfy { $0.hasPrefix("display.") })
    }
}
