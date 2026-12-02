import Foundation

/// Typical speeds of Apple silicon Macs' internal SSDs, for drives that haven't been measured with
/// `vmac storage bench` (a measurement always wins).
///
/// Sequential figures are Blackmagic Disk Speed Test results published by reviewers and owners (rounded):
/// - M1 256G 2,910 / 2,221 MB/s read / write; M2 256G about 1,580 / 1,580 (one NAND package instead of two);
///   M3 256G 2,280 / 2,109 (Tom's Hardware, Tom's Guide, TechRadar).
/// - M4: 256G about 2,880 / 1,970; 512G and up about 3,000–3,600 / 3,000–3,300 (Tom's Guide, TechRadar,
///   Macworld, MacRumors forums). M4 Pro about 5,100 / 4,200 (MacRumors forums).
/// - M5 MacBook Pro: about 6,300–6,700 / 6,000–6,500 (Max Tech, TechRadar, Macworld, PetaPixel).
/// - Pro/Max chips before M4 and capacities nobody published are interpolated from the above.
/// Random 4K reads at queue depth 1 are bound by latency and similar across generations (vmac measured
/// 13,565 IOPS on an M2 MacBook Air 512G); newer controllers get a little more.
public enum AppleSSD {
    public struct Estimate: Sendable, Equatable {
        public var readMBps: Double
        public var writeMBps: Double
        public var randomReadIOPS: Double
        /// What it's based on, e.g. "typical M2 512G".
        public var basis: String

        public var asBench: BenchResult {
            BenchResult(seqWriteMBps: writeMBps, seqReadMBps: readMBps, randomReadIOPS: randomReadIOPS, measuredAt: .distantPast)
        }
    }

    /// (read, write) MB/s by chip and capacity tier: 256G, 512G, 1T and up.
    static let table: [String: [(Double, Double)]] = [
        "M1":       [(2_900, 2_200), (3_300, 2_800), (3_300, 2_800)],
        "M1 Pro":   [(5_000, 4_500), (5_000, 4_500), (5_300, 5_000)],
        "M1 Max":   [(5_000, 4_500), (5_000, 4_500), (5_300, 5_000)],
        "M1 Ultra": [(5_500, 5_000), (5_500, 5_000), (6_000, 5_500)],
        "M2":       [(1_580, 1_580), (3_000, 2_500), (3_000, 2_800)],
        "M2 Pro":   [(3_000, 3_000), (3_000, 3_000), (5_000, 4_500)],
        "M2 Max":   [(3_000, 3_000), (3_000, 3_000), (5_000, 4_500)],
        "M2 Ultra": [(5_500, 5_000), (5_500, 5_000), (6_000, 5_500)],
        "M3":       [(2_280, 2_110), (3_000, 3_000), (3_000, 3_000)],
        "M3 Pro":   [(3_000, 3_000), (3_000, 3_000), (5_300, 4_800)],
        "M3 Max":   [(5_300, 4_800), (5_300, 4_800), (5_500, 5_000)],
        "M3 Ultra": [(6_000, 5_500), (6_000, 5_500), (6_000, 5_500)],
        "M4":       [(2_880, 1_970), (3_000, 3_300), (3_300, 2_900)],
        "M4 Pro":   [(5_100, 4_200), (5_100, 4_200), (5_300, 4_500)],
        "M4 Max":   [(5_500, 5_000), (5_500, 5_000), (6_000, 5_500)],
        "M5":       [(4_500, 4_500), (6_300, 6_100), (6_500, 6_400)],
        "M5 Pro":   [(6_500, 6_400), (6_500, 6_400), (7_000, 6_800)],
        "M5 Max":   [(6_500, 6_400), (6_500, 6_400), (7_000, 6_800)],
    ]

    /// The estimate for a chip ("Apple M2 Pro", "M4") and drive size, or nil for a chip it can't place.
    /// A newer generation than the table knows gets the newest row of the same tier ("M7 Pro" → "M5 Pro").
    public static func estimate(chip raw: String, capacity: ByteSize) -> Estimate? {
        let chip = raw.replacingOccurrences(of: "Apple ", with: "").trimmingCharacters(in: .whitespaces)
        let parts = chip.split(separator: " ")
        guard let gen = parts.first, gen.hasPrefix("M"), let n = Int(gen.dropFirst()) else { return nil }
        let variant = parts.count > 1 ? " " + parts[1...].joined(separator: " ") : ""
        var key = chip
        if table[key] == nil {
            let newest = table.keys.compactMap { k -> Int? in
                let p = k.split(separator: " ")
                return (p.count > 1 ? " " + p[1...].joined(separator: " ") : "") == variant ? Int(p[0].dropFirst()) : nil
            }.filter { $0 <= n }.max()
            guard let g = newest else { return nil }
            key = "M\(g)\(variant)"
        }
        guard let row = table[key] else { return nil }
        let gib = Double(capacity.bytes) / 1_073_741_824
        let (tier, label) = gib < 350 ? (0, "256G") : gib < 750 ? (1, "512G") : (2, "1T+")
        let (r, w) = row[tier]
        let iops: Double = n >= 5 ? 16_000 : n >= 3 ? 14_000 : 13_000
        return Estimate(readMBps: r, writeMBps: w, randomReadIOPS: iops, basis: "typical \(key) \(label)")
    }

    /// This Mac's chip, e.g. "Apple M2".
    public static var hostChip: String {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0) == 0 else { return "" }
        return String(cString: buf)
    }
}
