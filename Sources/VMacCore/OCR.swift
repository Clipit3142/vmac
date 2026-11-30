import CoreGraphics
import Foundation
import Vision

/// On-device text recognition for `screen text`, `screen find` and `screen wait --text` (PLAN.md §10).
public enum OCR {
    public struct Line: @unchecked Sendable { // the Vision observation is immutable once produced
        public var text: String
        public var confidence: Double
        /// In full-image pixels, origin top-left.
        public var box: CGRect
        /// Kept to compute boxes of substrings from Vision's per-range geometry.
        let observation: VNRecognizedTextObservation?
        let imageSize: CGSize      // size of the (possibly cropped) image Vision saw
        let offset: CGPoint        // where that crop sits in the full image
        /// For a row joined from several observations: the parts, in order (text = parts joined by " ").
        var parts: [Line] = []

        public init(text: String, confidence: Double, box: CGRect) {
            self.text = text; self.confidence = confidence; self.box = box
            observation = nil; imageSize = .zero; offset = .zero
        }

        init(text: String, confidence: Double, box: CGRect, observation: VNRecognizedTextObservation?, imageSize: CGSize, offset: CGPoint) {
            self.text = text; self.confidence = confidence; self.box = box
            self.observation = observation; self.imageSize = imageSize; self.offset = offset
        }

        /// Box of a substring of `text`, in full-image pixels (falls back to coarser boxes when Vision can't say).
        public func box(of range: Range<String.Index>) -> CGRect? {
            if !parts.isEmpty {
                let lo = text.distance(from: text.startIndex, to: range.lowerBound)
                let hi = text.distance(from: text.startIndex, to: range.upperBound)
                var start = 0
                var union: CGRect?
                for p in parts {
                    let end = start + p.text.count
                    let a = max(lo, start), b = min(hi, end)
                    if a < b {
                        let r = p.text.index(p.text.startIndex, offsetBy: a - start)..<p.text.index(p.text.startIndex, offsetBy: b - start)
                        let pb = p.box(of: r) ?? p.box
                        union = union.map { $0.union(pb) } ?? pb
                    }
                    start = end + 1   // the joining space
                }
                return union
            }
            guard let obs = observation, let cand = obs.topCandidates(1).first, cand.string == text,
                  let rect = try? cand.boundingBox(for: range)?.boundingBox else { return nil }
            return OCR.toPixels(rect, imageSize).offsetBy(dx: offset.x, dy: offset.y)
        }
    }

    /// Recognizes text in `image` (optionally only inside `region`, in image pixels), with rows joined
    /// (see `joinRows`).
    public static func recognize(_ image: CGImage, region: CGRect? = nil, languages: [String] = []) throws -> [Line] {
        var target = image
        var offset = CGPoint.zero
        if let region {
            guard let c = ImageCodec.cropped(image, to: region) else { return [] }
            target = c
            offset = region.integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height)).origin
        }
        let size = CGSize(width: target.width, height: target.height)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate   // .fast garbles small UI text
        request.usesLanguageCorrection = true
        if !languages.isEmpty { request.recognitionLanguages = languages }
        // Small UI text (menu bar items, labels) is easy to miss at the default minimum height.
        request.minimumTextHeight = 0.008
        let handler = VNImageRequestHandler(cgImage: target, options: [:])
        do { try handler.perform([request]) } catch { throw VMacError(.io, "text recognition failed: \(error.localizedDescription)") }
        let raw: [Line] = (request.results ?? []).compactMap { obs in
            guard let cand = obs.topCandidates(1).first else { return nil }
            let box = toPixels(obs.boundingBox, size).offsetBy(dx: offset.x, dy: offset.y)
            return Line(text: cand.string, confidence: Double(cand.confidence), box: box,
                        observation: obs, imageSize: size, offset: offset)
        }
        return joinRows(raw)
    }

    /// Vision splits widely spaced text (monospaced fonts, "line  41") into separate observations. Joins
    /// pieces that sit on the same row with a gap smaller than their text height, left to right.
    public static func joinRows(_ lines: [Line]) -> [Line] {
        let sorted = lines.sorted { $0.box.minX < $1.box.minX }
        var rows: [[Line]] = []
        for l in sorted {
            if let i = rows.firstIndex(where: { row in
                let last = row.last!
                let overlap = min(last.box.maxY, l.box.maxY) - max(last.box.minY, l.box.minY)
                let h = min(last.box.height, l.box.height)
                let gap = l.box.minX - last.box.maxX
                return overlap > 0.5 * h && gap > -0.3 * h && gap < 1.0 * max(last.box.height, l.box.height)
            }) {
                rows[i].append(l)
            } else {
                rows.append([l])
            }
        }
        return rows.map { row in
            guard row.count > 1 else { return row[0] }
            var joined = Line(text: row.map(\.text).joined(separator: " "),
                              confidence: row.map(\.confidence).min() ?? 0,
                              box: row.dropFirst().reduce(row[0].box) { $0.union($1.box) })
            joined.parts = row
            return joined
        }
        .sorted { abs($0.box.minY - $1.box.minY) > 4 ? $0.box.minY < $1.box.minY : $0.box.minX < $1.box.minX }
    }

    /// Finds `query` (case- and diacritic-insensitive) in recognized lines. Exact line matches rank first,
    /// then lines containing it, then — only if nothing matched — near misses (OCR reads "vmac" as "ymac"):
    /// about one wrong character per six. The box is narrowed to the matched words when possible.
    public static func find(_ query: String, in lines: [Line]) -> [(text: String, confidence: Double, box: CGRect)] {
        let direct = findExact(query, in: lines)
        return direct.isEmpty ? findFuzzy(query, in: lines) : direct
    }

    static func findFuzzy(_ query: String, in lines: [Line]) -> [(text: String, confidence: Double, box: CGRect)] {
        let q = Array(query.trimmingCharacters(in: .whitespaces).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil))
        guard q.count >= 4 else { return [] }
        let allowed = max(1, q.count / 6)
        var hits: [(text: String, confidence: Double, box: CGRect, dist: Int)] = []
        for l in lines {
            let t = Array(l.text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil))
            guard t.count >= q.count - allowed else { continue }
            var best: (dist: Int, start: Int, len: Int)?
            for len in max(1, q.count - allowed)...(q.count + allowed) where len <= t.count {
                for start in 0...(t.count - len) {
                    let d = levenshtein(q, Array(t[start..<(start + len)]))
                    if d <= allowed, best == nil || d < best!.dist { best = (d, start, len) }
                }
            }
            guard let b = best else { continue }
            let lo = l.text.index(l.text.startIndex, offsetBy: b.start), hi = l.text.index(lo, offsetBy: b.len)
            hits.append((String(l.text[lo..<hi]), l.confidence * 0.6, l.box(of: lo..<hi) ?? l.box, b.dist))
        }
        return hits.sorted { $0.dist < $1.dist }.map { ($0.text, $0.confidence, $0.box) }
    }

    static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }

    static func findExact(_ query: String, in lines: [Line]) -> [(text: String, confidence: Double, box: CGRect)] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        let opts: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var exact: [(text: String, confidence: Double, box: CGRect)] = []
        var partial: [(text: String, confidence: Double, box: CGRect)] = []
        for l in lines {
            if l.text.trimmingCharacters(in: .whitespaces).compare(q, options: opts) == .orderedSame {
                exact.append((l.text, l.confidence, l.box))
            } else if let r = l.text.range(of: q, options: opts) {
                partial.append((String(l.text[r]), l.confidence, l.box(of: r) ?? l.box))
            }
        }
        return exact + partial
    }

    static func toPixels(_ r: CGRect, _ size: CGSize) -> CGRect {
        // Vision: normalized, origin bottom-left. Ours: pixels, origin top-left.
        CGRect(x: r.minX * size.width, y: (1 - r.maxY) * size.height, width: r.width * size.width, height: r.height * size.height)
    }
}
