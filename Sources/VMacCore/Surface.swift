import CoreGraphics
import Foundation
import IOSurface

public enum SurfaceImage {
    /// Copies a BGRA IOSurface (what the VM's framebuffer layer holds) into a CGImage.
    public static func cgImage(from surface: IOSurfaceRef) -> CGImage? {
        guard IOSurfaceLock(surface, .readOnly, nil) == kIOReturnSuccess else { return nil }
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        let w = IOSurfaceGetWidth(surface), h = IOSurfaceGetHeight(surface), bpr = IOSurfaceGetBytesPerRow(surface)
        guard w > 0, h > 0 else { return nil }
        let data = Data(bytes: IOSurfaceGetBaseAddress(surface), count: bpr * h)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bpr,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
