import Carbon.HIToolbox
import Foundation

/// Modifier keys, in the order they're pressed (and released in reverse).
public enum Modifier: String, CaseIterable, Codable, Sendable {
    case control, option, shift, command, fn

    public var keyCode: UInt16 {
        switch self {
        case .control: return UInt16(kVK_Control)
        case .option: return UInt16(kVK_Option)
        case .shift: return UInt16(kVK_Shift)
        case .command: return UInt16(kVK_Command)
        case .fn: return UInt16(kVK_Function)
        }
    }

    public static let aliases: [String: Modifier] = [
        "cmd": .command, "command": .command, "⌘": .command, "meta": .command, "super": .command, "win": .command,
        "ctrl": .control, "control": .control, "⌃": .control,
        "opt": .option, "option": .option, "alt": .option, "⌥": .option,
        "shift": .shift, "⇧": .shift,
        "fn": .fn, "function": .fn,
    ]
}

/// A key press with modifiers held, e.g. `cmd+shift+4`.
public struct KeyChord: Equatable, Sendable, CustomStringConvertible {
    public var modifiers: [Modifier]
    public var keyCode: UInt16?          // nil = modifiers only (e.g. "shift")

    public init(modifiers: [Modifier], keyCode: UInt16?) {
        self.modifiers = Modifier.allCases.filter(modifiers.contains)
        self.keyCode = keyCode
    }

    public var description: String {
        (modifiers.map(\.rawValue) + [keyCode.map { KeyNames.name(for: $0) } ?? nil].compactMap { $0 }).joined(separator: "+")
    }

    /// Parses `cmd+shift+4`, `ctrl+alt+delete`, `return`, `f5`, `cmd+,` or a single character.
    /// The last part is the key; everything before it must be a modifier. A literal `+` is written `plus`.
    public static func parse(_ s: String, layout: KeyLayout = .usDefault) throws -> KeyChord {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw VMacError(.usage, "empty key") }
        var parts = trimmed.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // "cmd++" → ["cmd", "", ""]: the key is "+".
        if parts.count >= 2, parts.last == "", parts[parts.count - 2] == "" { parts.removeLast(2); parts.append("+") }
        guard !parts.contains("") else { throw VMacError(.usage, "bad key \"\(s)\"", hint: "write chords like cmd+shift+4; a literal + is \"plus\"") }

        var mods: [Modifier] = []
        for p in parts.dropLast() {
            guard let m = Modifier.aliases[p.lowercased()] else {
                throw VMacError(.usage, "\"\(p)\" in \"\(s)\" isn't a modifier", hint: "modifiers: cmd, ctrl, opt/alt, shift, fn")
            }
            mods.append(m)
        }
        let last = parts.last!
        if let m = Modifier.aliases[last.lowercased()] { return KeyChord(modifiers: mods + [m], keyCode: nil) }
        if let code = KeyNames.code(for: last.lowercased()) { return KeyChord(modifiers: mods, keyCode: code) }
        if last.count == 1, let stroke = layout.stroke(for: Character(last)) {
            // Uppercase letters and shifted symbols bring their own shift/option.
            return KeyChord(modifiers: mods + stroke.modifiers, keyCode: stroke.keyCode)
        }
        if last.count == 1, let stroke = layout.stroke(for: Character(last.lowercased())) {
            return KeyChord(modifiers: mods + stroke.modifiers, keyCode: stroke.keyCode)
        }
        throw VMacError(.usage, "unknown key \"\(last)\"", hint: "e.g. return, tab, space, escape, delete, left, f5, a, 4, comma")
    }
}

/// Named keys (layout-independent positions).
public enum KeyNames {
    static let table: [String: Int] = [
        "return": kVK_Return, "enter": kVK_Return, "ret": kVK_Return, "↩": kVK_Return,
        "tab": kVK_Tab, "space": kVK_Space, "spacebar": kVK_Space,
        "delete": kVK_Delete, "backspace": kVK_Delete, "⌫": kVK_Delete,
        "forwarddelete": kVK_ForwardDelete, "fwddelete": kVK_ForwardDelete, "del": kVK_ForwardDelete,
        "escape": kVK_Escape, "esc": kVK_Escape,
        "capslock": kVK_CapsLock,
        "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow,
        "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown, "help": kVK_Help,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7,
        "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12, "f13": kVK_F13,
        "f14": kVK_F14, "f15": kVK_F15, "f16": kVK_F16, "f17": kVK_F17, "f18": kVK_F18, "f19": kVK_F19, "f20": kVK_F20,
        "volumeup": kVK_VolumeUp, "volumedown": kVK_VolumeDown, "mute": kVK_Mute,
        "keypadenter": kVK_ANSI_KeypadEnter, "keypad0": kVK_ANSI_Keypad0, "keypad1": kVK_ANSI_Keypad1,
        "keypad2": kVK_ANSI_Keypad2, "keypad3": kVK_ANSI_Keypad3, "keypad4": kVK_ANSI_Keypad4,
        "keypad5": kVK_ANSI_Keypad5, "keypad6": kVK_ANSI_Keypad6, "keypad7": kVK_ANSI_Keypad7,
        "keypad8": kVK_ANSI_Keypad8, "keypad9": kVK_ANSI_Keypad9,
        // Punctuation by name (US positions), handy in shells where the symbol needs quoting.
        "plus": kVK_ANSI_Equal, "minus": kVK_ANSI_Minus, "equal": kVK_ANSI_Equal, "comma": kVK_ANSI_Comma,
        "period": kVK_ANSI_Period, "slash": kVK_ANSI_Slash, "backslash": kVK_ANSI_Backslash,
        "semicolon": kVK_ANSI_Semicolon, "quote": kVK_ANSI_Quote, "grave": kVK_ANSI_Grave, "backtick": kVK_ANSI_Grave,
        "leftbracket": kVK_ANSI_LeftBracket, "rightbracket": kVK_ANSI_RightBracket,
    ]

    public static func code(for name: String) -> UInt16? { table[name].map { UInt16($0) } }

    public static func name(for code: UInt16) -> String {
        let preferred = ["return", "tab", "space", "delete", "forwarddelete", "escape", "left", "right", "up", "down",
                         "home", "end", "pageup", "pagedown", "comma", "period", "slash", "minus", "equal"]
        for n in preferred where table[n] == Int(code) { return n }
        if let n = table.first(where: { $0.value == Int(code) })?.key { return n }
        if let ch = KeyLayout.usDefault.map.first(where: { $0.value.keyCode == code && $0.value.modifiers.isEmpty })?.key { return String(ch) }
        return "key\(code)"
    }
}

/// One way to produce a character: a key code with modifiers held.
public struct KeyStroke: Equatable, Sendable {
    public var keyCode: UInt16
    public var modifiers: [Modifier]
    public init(_ keyCode: UInt16, _ modifiers: [Modifier] = []) { self.keyCode = keyCode; self.modifiers = modifiers }
}

/// Character → keystroke map for the guest's keyboard layout (PLAN.md §10: typing is layout-aware).
/// Built from the host's copy of the same layout with UCKeyTranslate; the US table is the fallback.
public struct KeyLayout: Sendable {
    public let name: String
    public let map: [Character: KeyStroke]

    public func stroke(for c: Character) -> KeyStroke? {
        if c == "\n" || c == "\r" { return KeyStroke(UInt16(kVK_Return)) }
        if c == "\t" { return KeyStroke(UInt16(kVK_Tab)) }
        return map[c]
    }

    public static let usDefault: KeyLayout = {
        var m: [Character: KeyStroke] = [:]
        let rows: [(Int, Character, Character)] = [
            (kVK_ANSI_A, "a", "A"), (kVK_ANSI_B, "b", "B"), (kVK_ANSI_C, "c", "C"), (kVK_ANSI_D, "d", "D"),
            (kVK_ANSI_E, "e", "E"), (kVK_ANSI_F, "f", "F"), (kVK_ANSI_G, "g", "G"), (kVK_ANSI_H, "h", "H"),
            (kVK_ANSI_I, "i", "I"), (kVK_ANSI_J, "j", "J"), (kVK_ANSI_K, "k", "K"), (kVK_ANSI_L, "l", "L"),
            (kVK_ANSI_M, "m", "M"), (kVK_ANSI_N, "n", "N"), (kVK_ANSI_O, "o", "O"), (kVK_ANSI_P, "p", "P"),
            (kVK_ANSI_Q, "q", "Q"), (kVK_ANSI_R, "r", "R"), (kVK_ANSI_S, "s", "S"), (kVK_ANSI_T, "t", "T"),
            (kVK_ANSI_U, "u", "U"), (kVK_ANSI_V, "v", "V"), (kVK_ANSI_W, "w", "W"), (kVK_ANSI_X, "x", "X"),
            (kVK_ANSI_Y, "y", "Y"), (kVK_ANSI_Z, "z", "Z"),
            (kVK_ANSI_1, "1", "!"), (kVK_ANSI_2, "2", "@"), (kVK_ANSI_3, "3", "#"), (kVK_ANSI_4, "4", "$"),
            (kVK_ANSI_5, "5", "%"), (kVK_ANSI_6, "6", "^"), (kVK_ANSI_7, "7", "&"), (kVK_ANSI_8, "8", "*"),
            (kVK_ANSI_9, "9", "("), (kVK_ANSI_0, "0", ")"),
            (kVK_ANSI_Minus, "-", "_"), (kVK_ANSI_Equal, "=", "+"), (kVK_ANSI_LeftBracket, "[", "{"),
            (kVK_ANSI_RightBracket, "]", "}"), (kVK_ANSI_Backslash, "\\", "|"), (kVK_ANSI_Semicolon, ";", ":"),
            (kVK_ANSI_Quote, "'", "\""), (kVK_ANSI_Comma, ",", "<"), (kVK_ANSI_Period, ".", ">"),
            (kVK_ANSI_Slash, "/", "?"), (kVK_ANSI_Grave, "`", "~"),
        ]
        for (code, plain, shifted) in rows {
            m[plain] = KeyStroke(UInt16(code))
            m[shifted] = KeyStroke(UInt16(code), [.shift])
        }
        m[" "] = KeyStroke(UInt16(kVK_Space))
        return KeyLayout(name: "U.S.", map: m)
    }()

    /// The layout named like the guest's (`region.keyboardLayouts[0]`, e.g. "U.S.", "German", "Swiss French"),
    /// read from the host's installed layouts. Falls back to the US table if the host doesn't have it.
    public static func named(_ name: String) -> KeyLayout {
        if name == "U.S." || name.isEmpty { return usDefault }
        return fromHost(name) ?? usDefault
    }

    static func fromHost(_ name: String) -> KeyLayout? {
        TISLock.lock.lock()
        defer { TISLock.lock.unlock() }
        let filter = [kTISPropertyInputSourceType as String: kTISTypeKeyboardLayout as String] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource] else { return nil }
        func prop(_ s: TISInputSource, _ key: CFString) -> AnyObject? {
            guard let p = TISGetInputSourceProperty(s, key) else { return nil }
            return Unmanaged<AnyObject>.fromOpaque(p).takeUnretainedValue()
        }
        let wanted = name.lowercased()
        guard let source = list.first(where: { s in
            let local = (prop(s, kTISPropertyLocalizedName) as? String)?.lowercased()
            let id = (prop(s, kTISPropertyInputSourceID) as? String)?.lowercased()
            return local == wanted || id == wanted || id?.hasSuffix("." + wanted.replacingOccurrences(of: " ", with: "")) == true
        }), let data = prop(source, kTISPropertyUnicodeKeyLayoutData) as? Data else { return nil }

        var map: [Character: KeyStroke] = [:]
        let states: [([Modifier], UInt32)] = [([], 0), ([.shift], UInt32(shiftKey >> 8)),
                                             ([.option], UInt32(optionKey >> 8)), ([.shift, .option], UInt32((shiftKey | optionKey) >> 8))]
        data.withUnsafeBytes { raw in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
            for (mods, modState) in states {
                for code in 0..<UInt16(127) {
                    var dead: UInt32 = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    var len = 0
                    let rc = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), modState, UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &len, &chars)
                    guard rc == noErr, len == 1, dead == 0 else { continue }
                    guard let scalar = Unicode.Scalar(chars[0]), scalar.value >= 0x20, scalar.value != 0x7F else { continue }
                    let ch = Character(scalar)
                    if map[ch] == nil { map[ch] = KeyStroke(code, mods) } // first (fewest modifiers) wins
                }
            }
        }
        guard map.count > 40 else { return nil }
        return KeyLayout(name: name, map: map)
    }

    /// Splits text into steps: typeable runs become keystrokes; anything the layout can't produce (emoji,
    /// accented letters needing dead keys, other scripts) becomes a paste step (clipboard + ⌘V).
    public func plan(_ text: String) -> [TypeStep] {
        var steps: [TypeStep] = []
        var pending = ""
        for c in text {
            if let s = stroke(for: c) {
                if !pending.isEmpty { steps.append(.paste(pending)); pending = "" }
                steps.append(.stroke(s))
            } else {
                pending.append(c)
            }
        }
        if !pending.isEmpty { steps.append(.paste(pending)) }
        return steps
    }
}

public enum TypeStep: Equatable, Sendable {
    case stroke(KeyStroke)
    case paste(String)
}


/// macOS aborts the process if the Text Input Sources API is called from two threads at once (a command-line
/// tool or a host process has no single UI thread to keep it on), so every TIS call in vmac holds this lock.
enum TISLock {
    static let lock = NSLock()
}
