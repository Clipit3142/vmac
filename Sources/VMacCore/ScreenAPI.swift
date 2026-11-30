import CoreGraphics
import Foundation

// Wire types for the screen and input API (PLAN.md §10). Shared by the host, the CLI and the MCP server.

/// Coordinate spaces for input and for reported positions.
/// - `shot`: pixels of the screenshots this VM's API hands out. The scale is the one from the last
///   screenshot taken (any client), or — before any screenshot — the default LLM size (1280 px wide).
///   This is the default: point at what you saw.
/// - `px`: the guest framebuffer's own pixels (what a full-size screenshot shows).
/// - `norm`: 0…1 from the top-left corner.
public enum CoordSpace: String, Codable, Sendable, CaseIterable {
    case shot, px, norm
}

public enum ScreenDefaults {
    public static let maxWidth = 1280
    public static let format = ImageFormat.jpeg
    public static let quality = 0.8
}

/// Maps between the spaces above for one frame size.
public struct CoordMapper: Equatable, Sendable {
    /// Size of the guest framebuffer in pixels.
    public var frame: CGSize
    /// Screenshot pixels per framebuffer pixel (≤ 1).
    public var shotScale: Double

    public init(frame: CGSize, shotScale: Double? = nil) {
        self.frame = frame
        self.shotScale = shotScale ?? Self.defaultScale(for: frame)
    }

    public static func defaultScale(for frame: CGSize) -> Double {
        frame.width > CGFloat(ScreenDefaults.maxWidth) ? Double(ScreenDefaults.maxWidth) / Double(frame.width) : 1
    }

    /// Converts a point in `space` to normalized device coordinates, clamped to the screen.
    public func toNorm(_ p: CGPoint, from space: CoordSpace) throws -> CGPoint {
        guard frame.width > 0, frame.height > 0 else { throw VMacError(.wrongState, "the guest display has no size yet") }
        let n: CGPoint
        switch space {
        case .norm: n = p
        case .px: n = CGPoint(x: p.x / frame.width, y: p.y / frame.height)
        case .shot: n = CGPoint(x: p.x / (frame.width * shotScale), y: p.y / (frame.height * shotScale))
        }
        guard n.x.isFinite, n.y.isFinite, n.x >= -0.001, n.y >= -0.001, n.x <= 1.001, n.y <= 1.001 else {
            let size = size(in: space)
            throw VMacError(.usage, "point (\(fmt(p.x)), \(fmt(p.y))) is off screen (\(space.rawValue) space is \(fmt(size.width))×\(fmt(size.height)))")
        }
        return CGPoint(x: min(1, max(0, n.x)), y: min(1, max(0, n.y)))
    }

    public func fromNorm(_ n: CGPoint, to space: CoordSpace) -> CGPoint {
        let s = size(in: space)
        return CGPoint(x: n.x * s.width, y: n.y * s.height)
    }

    public func toPx(_ p: CGPoint, from space: CoordSpace) throws -> CGPoint {
        fromNorm(try toNorm(p, from: space), to: .px)
    }

    /// Converts a rectangle in framebuffer pixels to `space`.
    public func rect(_ r: CGRect, to space: CoordSpace) -> CGRect {
        let o = fromNorm(CGPoint(x: r.minX / frame.width, y: r.minY / frame.height), to: space)
        let e = fromNorm(CGPoint(x: r.maxX / frame.width, y: r.maxY / frame.height), to: space)
        return CGRect(x: o.x, y: o.y, width: e.x - o.x, height: e.y - o.y)
    }

    public func size(in space: CoordSpace) -> CGSize {
        switch space {
        case .norm: return CGSize(width: 1, height: 1)
        case .px: return frame
        case .shot: return CGSize(width: (frame.width * shotScale).rounded(), height: (frame.height * shotScale).rounded())
        }
    }

    func fmt(_ v: CGFloat) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%.3f", Double(v)) }
}

// MARK: requests

public enum MouseButton: String, Codable, Sendable, CaseIterable {
    case left, right, middle
    public var mask: Int { self == .left ? 1 : self == .right ? 2 : 4 }
}

public struct PointerRequest: Codable, Sendable {
    public enum Action: String, Codable, Sendable, CaseIterable { case move, click, down, up, drag }
    public var action: Action
    public var x: Double
    public var y: Double
    /// End point for `drag`.
    public var toX: Double?
    public var toY: Double?
    public var button: MouseButton?
    /// 1 = click, 2 = double click, 3 = triple click.
    public var count: Int?
    public var space: CoordSpace?
    /// Modifier keys held during the action (e.g. ["cmd"] for cmd-click).
    public var modifiers: [String]?
    public var screenshotAfter: Bool?

    public init(action: Action, x: Double, y: Double, toX: Double? = nil, toY: Double? = nil, button: MouseButton? = nil,
                count: Int? = nil, space: CoordSpace? = nil, modifiers: [String]? = nil, screenshotAfter: Bool? = nil) {
        self.action = action; self.x = x; self.y = y; self.toX = toX; self.toY = toY; self.button = button
        self.count = count; self.space = space; self.modifiers = modifiers; self.screenshotAfter = screenshotAfter
    }
}

public struct ScrollRequest: Codable, Sendable {
    /// Where to scroll (moves the pointer there first); omitted = wherever the pointer is.
    public var x: Double?
    public var y: Double?
    /// Lines to scroll: positive dy shows content further down (like the down arrow), positive dx further right.
    public var dx: Double?
    public var dy: Double?
    public var space: CoordSpace?
    public var screenshotAfter: Bool?

    public init(x: Double? = nil, y: Double? = nil, dx: Double? = nil, dy: Double? = nil, space: CoordSpace? = nil, screenshotAfter: Bool? = nil) {
        self.x = x; self.y = y; self.dx = dx; self.dy = dy; self.space = space; self.screenshotAfter = screenshotAfter
    }
}

public struct KeyRequest: Codable, Sendable {
    /// Chords pressed one after another, e.g. ["cmd+space"], ["cmd+a", "delete"].
    public var keys: [String]
    public var screenshotAfter: Bool?
    public init(keys: [String], screenshotAfter: Bool? = nil) { self.keys = keys; self.screenshotAfter = screenshotAfter }
}

public struct TypeRequest: Codable, Sendable {
    public var text: String
    /// Pause between keystrokes in ms (default 15).
    public var delayMs: Int?
    public var screenshotAfter: Bool?
    public init(text: String, delayMs: Int? = nil, screenshotAfter: Bool? = nil) {
        self.text = text; self.delayMs = delayMs; self.screenshotAfter = screenshotAfter
    }
}

public struct WaitRequest: Codable, Sendable {
    /// Wait until this text is on screen (case-insensitive, OCR).
    public var text: String?
    /// Wait until this text is no longer on screen.
    public var gone: String?
    /// Wait until the screen hasn't changed for this long.
    public var stableMs: Int?
    /// Wait until the screen differs from how it looked when the wait started.
    public var change: Bool?
    /// Wait until the guest shows its desktop (past the boot/progress screen) and the screen settles.
    public var desktop: Bool?
    public var timeoutMs: Int?
    public var screenshotAfter: Bool?

    public init(text: String? = nil, gone: String? = nil, stableMs: Int? = nil, change: Bool? = nil, desktop: Bool? = nil,
                timeoutMs: Int? = nil, screenshotAfter: Bool? = nil) {
        self.text = text; self.gone = gone; self.stableMs = stableMs; self.change = change; self.desktop = desktop
        self.timeoutMs = timeoutMs; self.screenshotAfter = screenshotAfter
    }
}

/// One step of `/v1/input/batch`. Exactly one of the action fields is set.
public struct BatchStep: Codable, Sendable {
    public var pointer: PointerRequest?
    public var scroll: ScrollRequest?
    public var key: KeyRequest?
    public var type: TypeRequest?
    public var wait: WaitRequest?
    /// Plain pause.
    public var sleepMs: Int?

    public init(pointer: PointerRequest? = nil, scroll: ScrollRequest? = nil, key: KeyRequest? = nil, type: TypeRequest? = nil,
                wait: WaitRequest? = nil, sleepMs: Int? = nil) {
        self.pointer = pointer; self.scroll = scroll; self.key = key; self.type = type; self.wait = wait; self.sleepMs = sleepMs
    }

    public var kind: String {
        pointer != nil ? "pointer" : scroll != nil ? "scroll" : key != nil ? "key" : type != nil ? "type" : wait != nil ? "wait" : sleepMs != nil ? "sleep" : "empty"
    }
}

public struct BatchRequest: Codable, Sendable {
    public var steps: [BatchStep]
    public var screenshotAfter: Bool?
    public init(steps: [BatchStep], screenshotAfter: Bool? = nil) { self.steps = steps; self.screenshotAfter = screenshotAfter }
}

// MARK: replies

/// Describes a screenshot; also sent as `X-Vmac-*` headers on image responses.
public struct ShotInfo: Codable, Sendable, Equatable {
    public var width: Int          // image pixels
    public var height: Int
    public var frameWidth: Int     // guest framebuffer pixels
    public var frameHeight: Int
    public var scale: Double       // image px per framebuffer px
    public var frameId: Int
    public var format: String

    public init(width: Int, height: Int, frameWidth: Int, frameHeight: Int, scale: Double, frameId: Int, format: String) {
        self.width = width; self.height = height; self.frameWidth = frameWidth; self.frameHeight = frameHeight
        self.scale = scale; self.frameId = frameId; self.format = format
    }

    public var headers: [String: String] {
        ["X-Vmac-Width": "\(width)", "X-Vmac-Height": "\(height)", "X-Vmac-Frame-Width": "\(frameWidth)",
         "X-Vmac-Frame-Height": "\(frameHeight)", "X-Vmac-Scale": String(format: "%.6f", scale), "X-Vmac-Frame-Id": "\(frameId)"]
    }

    public init?(headers h: [String: String]) {
        func i(_ k: String) -> Int? { h[k.lowercased()].flatMap { Int($0) } }
        guard let w = i("X-Vmac-Width"), let hh = i("X-Vmac-Height"), let fw = i("X-Vmac-Frame-Width"),
              let fh = i("X-Vmac-Frame-Height"), let s = h["x-vmac-scale"].flatMap(Double.init) else { return nil }
        self.init(width: w, height: hh, frameWidth: fw, frameHeight: fh, scale: s, frameId: i("X-Vmac-Frame-Id") ?? 0,
                  format: h["content-type"]?.contains("png") == true ? "png" : "jpeg")
    }
}

/// Reply to input requests. `screenshot` is base64 when `screenshotAfter` was set.
public struct InputReply: Codable, Sendable {
    public var ok: Bool
    public var message: String?
    public var screenshot: String?
    public var shot: ShotInfo?
    public init(ok: Bool = true, message: String? = nil, screenshot: String? = nil, shot: ShotInfo? = nil) {
        self.ok = ok; self.message = message; self.screenshot = screenshot; self.shot = shot
    }
}

public struct ScreenSize: Codable, Sendable {
    public var frameWidth: Int
    public var frameHeight: Int
    public var shotWidth: Int
    public var shotHeight: Int
    public var shotScale: Double
    public var pointsWidth: Int?
    public var pointsHeight: Int?
    public init(frameWidth: Int, frameHeight: Int, shotWidth: Int, shotHeight: Int, shotScale: Double) {
        self.frameWidth = frameWidth; self.frameHeight = frameHeight; self.shotWidth = shotWidth
        self.shotHeight = shotHeight; self.shotScale = shotScale
    }
}

public struct TextItem: Codable, Sendable, Equatable {
    public var text: String
    public var confidence: Double
    /// Bounding box and center in the requested space.
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var centerX: Double
    public var centerY: Double

    public init(text: String, confidence: Double, box: CGRect) {
        self.text = text; self.confidence = confidence
        x = Double(box.minX); y = Double(box.minY); width = Double(box.width); height = Double(box.height)
        centerX = Double(box.midX); centerY = Double(box.midY)
    }
}

public struct TextReply: Codable, Sendable {
    public var space: CoordSpace
    public var items: [TextItem]
    public var frameId: Int
    public init(space: CoordSpace, items: [TextItem], frameId: Int) { self.space = space; self.items = items; self.frameId = frameId }
    public var fullText: String { items.map(\.text).joined(separator: "\n") }
}

public struct WaitReply: Codable, Sendable {
    public var ok: Bool
    public var waitedMs: Int
    public var match: TextItem?
    public var screenshot: String?
    public var shot: ShotInfo?
    public init(ok: Bool, waitedMs: Int, match: TextItem? = nil) { self.ok = ok; self.waitedMs = waitedMs; self.match = match }
}

/// Parses "x,y,w,h" into a rectangle.
public func parseRegion(_ s: String) throws -> CGRect {
    let v = s.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) }
    guard v.count == 4, let x = v[0], let y = v[1], let w = v[2], let h = v[3], w > 0, h > 0 else {
        throw VMacError(.usage, "bad region \"\(s)\"", hint: "use x,y,width,height")
    }
    return CGRect(x: x, y: y, width: w, height: h)
}
