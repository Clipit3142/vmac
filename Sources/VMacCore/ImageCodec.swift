import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Scaling and encoding for screenshots (PLAN.md §10): LLM-friendly defaults are 1280 px wide JPEG q80.
public enum ImageFormat: String, Codable, Sendable, CaseIterable {
    case png, jpeg
    public var mime: String { self == .png ? "image/png" : "image/jpeg" }
    var uti: CFString { (self == .png ? UTType.png : UTType.jpeg).identifier as CFString }
}

public enum ImageCodec {
    /// Downscales (never upscales) so the width is at most `maxWidth`, keeping the aspect ratio.
    public static func scaled(_ image: CGImage, maxWidth: Int?) -> CGImage {
        guard let maxWidth, maxWidth > 0, image.width > maxWidth else { return image }
        let w = maxWidth
        let h = max(1, Int((Double(image.height) * Double(w) / Double(image.width)).rounded()))
        return resized(image, width: w, height: h) ?? image
    }

    public static func resized(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    public static func encode(_ image: CGImage, format: ImageFormat, quality: Double = 0.8) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, format.uti, 1, nil) else {
            throw VMacError(.io, "can't create a \(format.rawValue) encoder")
        }
        var props: [CFString: Any] = [:]
        if format == .jpeg { props[kCGImageDestinationLossyCompressionQuality] = min(1, max(0.05, quality)) }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw VMacError(.io, "encoding the screenshot failed") }
        return data as Data
    }

    public static func decode(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    /// Crops to a rectangle in the image's own pixels (clamped to the image).
    public static func cropped(_ image: CGImage, to r: CGRect) -> CGImage? {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let c = r.integral.intersection(bounds)
        guard !c.isEmpty else { return nil }
        return image.cropping(to: c)
    }
}

/// A tiny grayscale thumbnail used to tell whether the screen changed (for `screen wait --stable/--change`).
public struct FrameSignature: Equatable, Sendable {
    public static let width = 64, height = 40
    public let pixels: [UInt8]

    public init(pixels: [UInt8]) { self.pixels = pixels }

    public init?(_ image: CGImage) {
        let w = Self.width, h = Self.height
        var buf = [UInt8](repeating: 0, count: w * h)
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        pixels = buf
    }

    /// Fraction of near-black pixels. The macOS boot/progress screen is ~97% black; any desktop (even dark
    /// mode with a dark wallpaper) has a lit menu bar and Dock.
    public var blackFraction: Double {
        guard !pixels.isEmpty else { return 1 }
        return Double(pixels.filter { $0 < 16 }.count) / Double(pixels.count)
    }

    public var looksLikeBootScreen: Bool { blackFraction > 0.9 }

    /// Fraction of thumbnail pixels that differ by more than a small threshold (0 = identical, 1 = all changed).
    public func difference(_ other: FrameSignature, threshold: UInt8 = 12) -> Double {
        guard pixels.count == other.pixels.count, !pixels.isEmpty else { return 1 }
        var changed = 0
        for i in pixels.indices where abs(Int(pixels[i]) - Int(other.pixels[i])) > Int(threshold) { changed += 1 }
        return Double(changed) / Double(pixels.count)
    }
}
