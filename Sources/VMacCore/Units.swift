import Foundation

/// A size in bytes that parses and prints human units ("4G", "4096M", "80GB", "1.5T").
/// Units are binary (1G = 1024³ bytes), matching how macOS reports RAM and how VZ expects sizes.
public struct ByteSize: Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
    public var bytes: UInt64

    public init(bytes: UInt64) { self.bytes = bytes }
    public static func gib(_ n: UInt64) -> ByteSize { ByteSize(bytes: n << 30) }
    public static func mib(_ n: UInt64) -> ByteSize { ByteSize(bytes: n << 20) }

    public init?(parsing raw: String) {
        let s = raw.trimmingCharacters(in: .whitespaces).uppercased()
        guard !s.isEmpty else { return nil }
        var numberPart = s
        var unit = ""
        while let last = numberPart.last, last.isLetter {
            unit = String(last) + unit
            numberPart.removeLast()
        }
        guard let value = Double(numberPart.trimmingCharacters(in: .whitespaces)), value >= 0 else { return nil }
        let multiplier: Double
        switch unit {
        case "", "B": multiplier = 1
        case "K", "KB", "KIB": multiplier = 1024
        case "M", "MB", "MIB": multiplier = pow(1024, 2)
        case "G", "GB", "GIB": multiplier = pow(1024, 3)
        case "T", "TB", "TIB": multiplier = pow(1024, 4)
        default: return nil
        }
        let total = value * multiplier
        guard total < Double(UInt64.max) else { return nil }
        self.bytes = UInt64(total.rounded())
    }

    public var description: String { Self.format(bytes) }

    public static func format(_ bytes: UInt64) -> String {
        let units = ["B", "K", "M", "G", "T"]
        var value = Double(bytes)
        var i = 0
        while value >= 1024, i < units.count - 1 { value /= 1024; i += 1 }
        if i == 0 { return "\(bytes)B" }
        let rounded = (value * 10).rounded() / 10
        return rounded == rounded.rounded() ? "\(Int(rounded))\(units[i])" : "\(rounded)\(units[i])"
    }

    public static func < (a: ByteSize, b: ByteSize) -> Bool { a.bytes < b.bytes }
    public static func + (a: ByteSize, b: ByteSize) -> ByteSize { ByteSize(bytes: a.bytes + b.bytes) }
    public static func - (a: ByteSize, b: ByteSize) -> ByteSize { ByteSize(bytes: a.bytes > b.bytes ? a.bytes - b.bytes : 0) }

    // Stored in JSON as the human string so vmac.json stays readable.
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let n = try? c.decode(UInt64.self) { self.bytes = n; return }
        let s = try c.decode(String.self)
        guard let v = ByteSize(parsing: s) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "invalid size '\(s)' (use e.g. 4G, 512M, 80GB)")
        }
        self = v
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(description)
    }
}

/// A display resolution: "1920x1200", "1920x1200@144" (pixels per inch) or "native".
public struct Resolution: Hashable, Sendable, CustomStringConvertible {
    public var width: Int
    public var height: Int
    public var ppi: Int?
    public var isNative: Bool

    public init(width: Int, height: Int, ppi: Int? = nil) {
        self.width = width; self.height = height; self.ppi = ppi; self.isNative = false
    }

    public static let native = Resolution(native: ())
    private init(native: Void) { width = 0; height = 0; ppi = nil; isNative = true }

    public init?(parsing raw: String) {
        let s = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if s == "native" { self = .native; return }
        let atParts = s.split(separator: "@", maxSplits: 1).map(String.init)
        let dims = atParts[0].split(separator: "x").map(String.init)
        guard dims.count == 2, let w = Int(dims[0]), let h = Int(dims[1]), w > 0, h > 0 else { return nil }
        var ppi: Int?
        if atParts.count == 2 {
            guard let p = Int(atParts[1]), p > 0 else { return nil }
            ppi = p
        }
        self.init(width: w, height: h, ppi: ppi)
    }

    public var description: String {
        if isNative { return "native" }
        return ppi.map { "\(width)x\(height)@\($0)" } ?? "\(width)x\(height)"
    }
}
