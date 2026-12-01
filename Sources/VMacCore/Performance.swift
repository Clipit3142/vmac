import Foundation

// The `performance` block of vmac.json and the profiles that fill it (PLAN.md §12b).
//
// A profile is a preset, not a live link: choosing one writes concrete values into vmac.json (so `vmac config
// show` always tells the truth). Changing one of those values by hand afterwards makes the profile `custom`.

public enum PerfProfile: String, Codable, Sendable, CaseIterable {
    /// Headless, LLM-driven VMs: small display, no audio, stop = suspend.
    case agent
    /// General use (the default).
    case balanced
    /// You, in a window: opens in a window by default, real shutdown on stop.
    case desktop
    /// Values no longer match any profile.
    case custom
}

public enum StopAction: String, Codable, Sendable, CaseIterable { case shutdown, suspend }
/// Whether a headless VM keeps its (invisible) capture view up: `always`, or `auto` = only while screen API
/// requests come in. Measured on macOS 27.2: releasing it saves ~0.2% host CPU and costs ~140 ms on the next
/// screenshot, so `always` is the default.
public enum HeadlessFrames: String, Codable, Sendable, CaseIterable { case auto, always }

public struct PerformanceSpec: Codable, Sendable, Equatable {
    public var profile: PerfProfile = .balanced
    /// What `vmac stop` does. `stop --shutdown` always shuts down.
    public var stopAction: StopAction = .shutdown
    /// Turn off background services the VM doesn't need (applied by the setup script).
    public var leanGuest: Bool = true
    /// Boot once more after setup and let first-boot jobs settle before taking the `clean` snapshot.
    public var warmSnapshot: Bool = true
    public var headlessFrames: HeadlessFrames = .always
    /// Where suspend writes the saved state: "auto" (fastest drive with room) or a drive name/UUID.
    public var stateDrive: String = "auto"
    public init() {}

    enum CodingKeys: String, CodingKey { case profile, stopAction, leanGuest, warmSnapshot, headlessFrames, stateDrive }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var d = PerformanceSpec()
        d.profile = try c.decodeIfPresent(PerfProfile.self, forKey: .profile) ?? d.profile
        d.stopAction = try c.decodeIfPresent(StopAction.self, forKey: .stopAction) ?? d.stopAction
        d.leanGuest = try c.decodeIfPresent(Bool.self, forKey: .leanGuest) ?? d.leanGuest
        d.warmSnapshot = try c.decodeIfPresent(Bool.self, forKey: .warmSnapshot) ?? d.warmSnapshot
        d.headlessFrames = try c.decodeIfPresent(HeadlessFrames.self, forKey: .headlessFrames) ?? d.headlessFrames
        d.stateDrive = try c.decodeIfPresent(String.self, forKey: .stateDrive) ?? d.stateDrive
        self = d
    }
}

/// The settings a profile owns. Everything else in vmac.json is left alone when a profile is applied.
public struct ProfileValues: Sendable, Equatable {
    public var stopAction: StopAction
    public var leanGuest: Bool
    public var window: WindowMode
    public var caching: DiskCachingMode
    public var audioOutput: Bool
    /// Display size (pixels), density and whether it follows the window.
    public var display: (width: Int, height: Int, ppi: Int, autoResize: Bool)

    public static func == (a: Self, b: Self) -> Bool {
        a.stopAction == b.stopAction && a.leanGuest == b.leanGuest && a.window == b.window
            && a.caching == b.caching && a.audioOutput == b.audioOutput
            && a.display.width == b.display.width && a.display.height == b.display.height && a.display.ppi == b.display.ppi
            && a.display.autoResize == b.display.autoResize
    }
}

extension PerfProfile {
    /// Display for agent VMs. At 144 ppi a macOS 27 guest picks a 2048×1280 HiDPI framebuffer showing only
    /// 1024×640 points, whatever size is configured; at 100 ppi it renders 1440×900 at 1×: half the pixels to
    /// capture and OCR (screenshot 20 → 14 ms, OCR 138 → 106 ms) and more room for windows.
    public static let agentDisplay = (width: 1440, height: 900, ppi: 100)

    public var values: ProfileValues? {
        let desk = (width: 1920, height: 1200, ppi: 144, autoResize: true)
        let small = (width: Self.agentDisplay.width, height: Self.agentDisplay.height, ppi: Self.agentDisplay.ppi, autoResize: false)
        switch self {
        case .agent:
            return .init(stopAction: .suspend, leanGuest: true, window: .headless, caching: .auto, audioOutput: false, display: small)
        case .balanced:
            return .init(stopAction: .shutdown, leanGuest: true, window: .headless, caching: .auto, audioOutput: true, display: desk)
        case .desktop:
            return .init(stopAction: .shutdown, leanGuest: true, window: .window, caching: .auto, audioOutput: true, display: desk)
        case .custom:
            return nil
        }
    }

    public var summary: String {
        switch self {
        case .agent: "headless LLM-driven VMs: 1440×900 at 1×, no audio, stop = suspend"
        case .balanced: "general use: headless by default, real shutdown"
        case .desktop: "using it yourself: opens in a window, display follows it, real shutdown"
        case .custom: "your own mix of settings"
        }
    }
}

extension VMConfig {
    /// The current values of the profile-owned settings.
    public var profileValues: ProfileValues {
        .init(stopAction: performance.stopAction, leanGuest: performance.leanGuest,
              window: window.default, caching: storage.caching, audioOutput: audio.output,
              display: (display.width, display.height, display.ppi, display.autoResize))
    }

    /// Writes a profile's values. Returns human-readable "key: old → new" lines for what changed.
    @discardableResult
    public mutating func apply(profile: PerfProfile) -> [String] {
        guard let v = profile.values else { performance.profile = .custom; return [] }
        let before = self
        performance.stopAction = v.stopAction
        performance.leanGuest = v.leanGuest
        window.default = v.window
        storage.caching = v.caching
        audio.output = v.audioOutput
        display.width = v.display.width
        display.height = v.display.height
        display.ppi = v.display.ppi
        display.autoResize = v.display.autoResize
        performance.profile = profile
        return before.differences(to: self)
    }

    /// The profile whose values match the current settings (nil = custom).
    public var matchingProfile: PerfProfile? {
        // Prefer the recorded one when it still matches.
        if let v = performance.profile.values, v == profileValues { return performance.profile }
        return PerfProfile.allCases.first { $0.values == profileValues }
    }

    /// Re-labels the profile after hand edits: keeps it if the values still match, else `custom` (or the
    /// profile they now happen to match).
    public mutating func relabelProfile() {
        performance.profile = matchingProfile ?? .custom
    }

    func differences(to o: VMConfig) -> [String] {
        var r: [String] = []
        func add<T: Equatable>(_ k: String, _ a: T, _ b: T) { if a != b { r.append("\(k): \(a) → \(b)") } }
        add("performance.stopAction", performance.stopAction.rawValue, o.performance.stopAction.rawValue)
        add("performance.leanGuest", performance.leanGuest, o.performance.leanGuest)
        add("window.default", window.default.rawValue, o.window.default.rawValue)
        add("storage.caching", storage.caching.rawValue, o.storage.caching.rawValue)
        add("audio.output", audio.output, o.audio.output)
        add("display", "\(display.width)x\(display.height)@\(display.ppi)", "\(o.display.width)x\(o.display.height)@\(o.display.ppi)")
        add("display.autoResize", display.autoResize, o.display.autoResize)
        return r
    }
}
