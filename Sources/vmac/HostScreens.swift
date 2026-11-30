import AppKit
import CoreGraphics
import VMacCore

/// The Mac's own screens, for putting a VM's window (or fullscreen takeover) on a chosen monitor:
/// with an external display the VM can own the whole monitor, like a second computer on your desk.
@MainActor
enum HostScreens {
    struct Info: Encodable {
        var index: Int          // 1-based, main (menu bar) screen first
        var name: String
        var pixels: String      // backing pixels, e.g. 3840x2160
        var points: String
        var builtIn: Bool
        var main: Bool
    }

    static func displayID(_ s: NSScreen) -> CGDirectDisplayID? {
        (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDirectDisplayID($0.uint32Value) }
    }

    static func isBuiltIn(_ s: NSScreen) -> Bool { displayID(s).map { CGDisplayIsBuiltin($0) != 0 } ?? false }

    static var ordered: [NSScreen] {
        let all = NSScreen.screens
        guard let main = all.first else { return [] }   // screens[0] is the one with the menu bar
        return [main] + all.dropFirst()
    }

    static func list() -> [Info] {
        ordered.enumerated().map { i, s in
            let scale = s.backingScaleFactor
            return Info(index: i + 1, name: s.localizedName,
                        pixels: "\(Int(s.frame.width * scale))x\(Int(s.frame.height * scale))",
                        points: "\(Int(s.frame.width))x\(Int(s.frame.height))",
                        builtIn: isBuiltIn(s), main: i == 0)
        }
    }

    /// Resolves "main", "external", a 1-based number, or part of a monitor's name.
    static func resolve(_ selector: String) throws -> NSScreen {
        let screens = ordered
        let sel = selector.trimmingCharacters(in: .whitespaces)
        let names = list().map { "\($0.index): \($0.name)\($0.builtIn ? " (built-in)" : "")" }.joined(separator: ", ")
        if sel.isEmpty || sel.lowercased() == "main" { if let m = screens.first { return m } }
        if sel.lowercased() == "external" {
            if let e = screens.first(where: { !isBuiltIn($0) }) { return e }
            throw VMacError(.notFound, "no external display is connected", hint: "screens: \(names)")
        }
        if let n = Int(sel) {
            guard n >= 1, n <= screens.count else { throw VMacError(.notFound, "there's no screen \(n)", hint: "screens: \(names)") }
            return screens[n - 1]
        }
        if let s = screens.first(where: { $0.localizedName.range(of: sel, options: .caseInsensitive) != nil }) { return s }
        throw VMacError(.notFound, "no screen matches \"\(sel)\"", hint: "screens: \(names)")
    }
}
