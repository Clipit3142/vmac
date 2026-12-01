import Foundation
import Testing
@testable import VMacCore

@Suite struct ProfileTests {
    @Test func defaultsAreBalanced() throws {
        let c = VMConfig(name: "x")
        #expect(c.performance.profile == .balanced)
        #expect(c.matchingProfile == .balanced)
        // An old vmac.json without a performance block loads with the defaults.
        let old = try JSONDecoder().decode(VMConfig.self, from: Data(#"{"name":"old"}"#.utf8))
        #expect(old.performance == PerformanceSpec())
    }

    @Test func applyingAProfileWritesItsValues() {
        var c = VMConfig(name: "x")
        let changes = c.apply(profile: .agent)
        #expect(c.performance.profile == .agent)
        #expect(c.performance.stopAction == .suspend && c.window.default == .headless)
        #expect(c.display.width == 1440 && c.display.height == 900 && c.display.ppi == 100 && !c.display.autoResize)
        #expect(!c.audio.output)
        #expect(changes.contains("performance.stopAction: shutdown → suspend"))
        #expect(c.matchingProfile == .agent)
        // Back to desktop restores a desktop-sized display.
        c.apply(profile: .desktop)
        #expect(c.display.width == 1920 && c.audio.output && c.window.default == .window)
    }

    @Test func handEditsMakeItCustom() {
        var c = VMConfig(name: "x")
        c.apply(profile: .agent)
        c.audio.output = true
        c.relabelProfile()
        #expect(c.performance.profile == .custom)
        // Editing back to a profile's exact values relabels it.
        c.audio.output = false
        c.relabelProfile()
        #expect(c.performance.profile == .agent)
        // Settings a profile doesn't own (cpu, sync) never affect the label.
        c.cpu = 2; c.storage.sync = .none
        c.relabelProfile()
        #expect(c.performance.profile == .agent)
    }
}

@Suite struct SavedStateTests {
    @Test func pointerFileRedirectsTheState() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vmac-state-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let b = VMBundle(root: root)
        try FileManager.default.createDirectory(at: b.dotDir, withIntermediateDirectories: true)
        #expect(b.stateURL == b.defaultStateURL && !b.hasSavedState)

        let elsewhere = root.appendingPathComponent("other/state.vzvmsave")
        try FileManager.default.createDirectory(at: elsewhere.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: elsewhere)
        try elsewhere.path.write(to: b.stateLocationURL, atomically: true, encoding: .utf8)
        #expect(b.stateURL.path == elsewhere.path && b.hasSavedState)

        b.discardState()
        #expect(!FileManager.default.fileExists(atPath: elsewhere.path))
        #expect(!FileManager.default.fileExists(atPath: b.stateLocationURL.path))
        #expect(b.stateURL == b.defaultStateURL)
    }
}
