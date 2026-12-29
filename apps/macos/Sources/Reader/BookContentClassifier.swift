import CoreGraphics
import Foundation
import ImageIO

public enum BookContentKind: String, Sendable, Equatable {
    case unknown
    case monochrome
    case color
}

public enum BookContentClassifier {
    public static let thumbnailMaxPixelSize: Int = 64
    public static let maxSampledPages: Int = 3

    /// Classify a book's visual style using up to 3 local page images.
    /// Returns `.color` if any sampled page contains meaningful chromatic content
    /// (including red/blue dual-tone highlights or stamps on otherwise B&W pages),
    /// `.monochrome` for pure grayscale or lightly yellowed vintage scans,
    /// and `.unknown` when no valid image can be decoded.
    public static func classify(urls: [URL]) -> BookContentKind {
        let candidates = Array(urls.prefix(maxSampledPages))
        var decodedAny = false

        for url in candidates {
            guard let pageKind = classifyPage(url: url) else { continue }
            decodedAny = true
            if pageKind == .color {
                return .color
            }
        }

        return decodedAny ? .monochrome : .unknown
    }

    public static func classify(paths: [String]) -> BookContentKind {
        classify(urls: paths.prefix(maxSampledPages).map { URL(fileURLWithPath: $0) })
    }

    private static func classifyPage(url: URL) -> BookContentKind? {
        guard let cgImage = decodeThumbnail(url: url, maxPixelSize: thumbnailMaxPixelSize) else {
            return nil
        }
        return classify(cgImage: cgImage)
    }

    private static func decodeThumbnail(url: URL, maxPixelSize: Int) -> CGImage? {
        let sourceOpts: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOpts as CFDictionary) else {
            return nil
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary)
    }

    public static func classify(cgImage: CGImage) -> BookContentKind {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return .unknown }

        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var buffer = [UInt8](repeating: 0, count: height * bytesPerRow)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &buffer,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return .unknown
        }

        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var opaqueCount = 0
        var chromaticCount = 0

        for idx in stride(from: 0, to: buffer.count, by: 4) {
            let a = buffer[idx + 3]
            guard a >= 128 else { continue }
            opaqueCount += 1

            let r = Double(buffer[idx]) / 255.0
            let g = Double(buffer[idx + 1]) / 255.0
            let b = Double(buffer[idx + 2]) / 255.0

            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let chroma = maxC - minC

            // Ignore near-neutral pixels (pure gray, dark ink, JPEG noise on paper).
            guard chroma >= 0.10, maxC > 0.001 else { continue }
            let sat = chroma / maxC

            // Strongly saturated pixels of any hue (including vivid yellow/orange).
            if chroma >= 0.28 && sat >= 0.38 {
                chromaticCount += 1
                continue
            }

            // Compute HSV hue in [0, 360).
            var hue: Double
            if maxC == r {
                hue = 60.0 * ((g - b) / chroma).truncatingRemainder(dividingBy: 6.0)
            } else if maxC == g {
                hue = 60.0 * (((b - r) / chroma) + 2.0)
            } else {
                hue = 60.0 * (((r - g) / chroma) + 4.0)
            }
            if hue < 0 { hue += 360.0 }

            // Lightly yellowed / sepia vintage manga paper sits in warm amber hue
            // with strictly descending R >= G >= B and modest chroma/saturation.
            let isWarmPaperTint = (hue >= 24.0 && hue <= 62.0) && (r >= g && g >= b)
            if !isWarmPaperTint && sat >= 0.20 {
                chromaticCount += 1
            }
        }

        guard opaqueCount > 0 else { return .unknown }
        let ratio = Double(chromaticCount) / Double(opaqueCount)
        return ratio >= 0.005 ? .color : .monochrome
    }
}
