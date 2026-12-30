import CoreGraphics
import Foundation

/// Zero-copy-friendly comic page margin detector.
///
/// Samples a tiny bounded grayscale thumbnail (at most 256×256, <= 64 KB) to detect
/// uniform white paper margins or uniform dark/black scanner borders without copying
/// the full-resolution image buffer.
public enum MarginCropAnalyzer {
    public static let fullRect = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// Returns true if `rect` covers the entire normalized `[0, 1]` frame (or is invalid).
    public static func isFullRect(_ rect: CGRect) -> Bool {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              rect.size.width > 0, rect.size.height > 0 else {
            return true
        }
        let eps: CGFloat = 0.0001
        return rect.origin.x <= eps
            && rect.origin.y <= eps
            && rect.size.width >= 1.0 - eps
            && rect.size.height >= 1.0 - eps
    }

    /// Clamps a normalized top-left-origin crop rect safely inside `[0, 1] x [0, 1]`.
    public static func clampedNormalizedRect(_ rect: CGRect) -> CGRect {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite else {
            return fullRect
        }
        let x = max(0, min(1, rect.origin.x))
        let y = max(0, min(1, rect.origin.y))
        let w = max(0, min(1 - x, rect.size.width))
        let h = max(0, min(1 - y, rect.size.height))
        guard w > 0.01, h > 0.01 else { return fullRect }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Minimum retained width and height fraction (60%) to guard against over-cropping.
    private static let minRetainedFraction: CGFloat = 0.60
    /// Minimum detected margin fraction per side (1.5%) required before cropping that side.
    private static let minMarginFraction: CGFloat = 0.015
    /// Images smaller than this on either axis are left uncropped.
    private static let minImageDimension: Int = 32
    /// Maximum sample resolution per axis (keeps scratch buffer <= 64 KB).
    private static let maxSampleDimension: Int = 256
    /// Maximum fraction of non-background pixels tolerated on a margin scanline.
    private static let maxOutlierFraction: Double = 0.012
    /// Minimum fraction of non-background pixels allowed inside the detected dark-border interior.
    private static let darkSceneMinInteriorMean: Double = 55.0
    /// Maximum fraction of dark pixels allowed inside the interior before treating it as a night scene.
    private static let darkSceneMaxInteriorDarkFraction: Double = 0.70

    private enum BorderKind {
        case white
        case dark

        func isBackground(_ lum: UInt8) -> Bool {
            switch self {
            case .white: return lum >= 235
            case .dark: return lum <= 22
            }
        }
    }

    private struct MarginInsets {
        var top: Int
        var bottom: Int
        var left: Int
        var right: Int
    }

    /// Detect the valid content rectangle in normalized `[0, 1]` coordinates with origin at the top-left.
    /// Returns `CGRect(x: 0, y: 0, width: 1, height: 1)` when margins are negligible or safety guards trigger.
    public static func detectContentRect(in cgImage: CGImage) -> CGRect {
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW >= minImageDimension, srcH >= minImageDimension else {
            return fullRect
        }

        let sampleW = min(srcW, maxSampleDimension)
        let sampleH = min(srcH, maxSampleDimension)
        guard let pixels = renderGrayscaleSample(cgImage, width: sampleW, height: sampleH) else {
            return fullRect
        }

        if let whiteRect = detectNormalizedRect(
            pixels: pixels,
            width: sampleW,
            height: sampleH,
            kind: .white
        ) {
            return whiteRect
        }

        if let darkRect = detectNormalizedRect(
            pixels: pixels,
            width: sampleW,
            height: sampleH,
            kind: .dark
        ) {
            return darkRect
        }

        return fullRect
    }

    /// Crop `cgImage` to a normalized `[0, 1]` top-left-origin rect.
    /// Returns the original `cgImage` when the rect covers the full image (zero-copy).
    public static func cropping(_ cgImage: CGImage, toNormalizedRect rect: CGRect) -> CGImage? {
        guard cgImage.width > 0, cgImage.height > 0 else { return nil }
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite else {
            return cgImage
        }

        let clampedX = max(0, min(1, rect.origin.x))
        let clampedY = max(0, min(1, rect.origin.y))
        let clampedW = max(0, min(1 - clampedX, rect.size.width))
        let clampedH = max(0, min(1 - clampedY, rect.size.height))
        guard clampedW > 0, clampedH > 0 else { return nil }

        let eps: CGFloat = 0.0001
        if clampedX <= eps && clampedY <= eps && clampedW >= 1 - eps && clampedH >= 1 - eps {
            return cgImage
        }

        let px = Int((clampedX * CGFloat(cgImage.width)).rounded(.down))
        let py = Int((clampedY * CGFloat(cgImage.height)).rounded(.down))
        let pw = max(1, min(cgImage.width - px, Int((clampedW * CGFloat(cgImage.width)).rounded())))
        let ph = max(1, min(cgImage.height - py, Int((clampedH * CGFloat(cgImage.height)).rounded())))

        if px == 0 && py == 0 && pw == cgImage.width && ph == cgImage.height {
            return cgImage
        }

        return cgImage.cropping(to: CGRect(x: px, y: py, width: pw, height: ph))
    }

    // MARK: - Sampling & Analysis

    private static func renderGrayscaleSample(_ cgImage: CGImage, width: Int, height: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 255, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let ok = pixels.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .low
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? pixels : nil
    }

    private static func detectNormalizedRect(
        pixels: [UInt8],
        width: Int,
        height: Int,
        kind: BorderKind
    ) -> CGRect? {
        let insets = scanMargins(pixels: pixels, width: width, height: height, kind: kind)

        // Uniform blank image (no interior content found).
        guard insets.top + insets.bottom < height,
              insets.left + insets.right < width else {
            return nil
        }

        // Convert to normalized fractions and drop negligible (< 1.5%) sides.
        var top = CGFloat(insets.top) / CGFloat(height)
        var bottom = CGFloat(insets.bottom) / CGFloat(height)
        var left = CGFloat(insets.left) / CGFloat(width)
        var right = CGFloat(insets.right) / CGFloat(width)

        if top < minMarginFraction { top = 0 }
        if bottom < minMarginFraction { bottom = 0 }
        if left < minMarginFraction { left = 0 }
        if right < minMarginFraction { right = 0 }

        guard top > 0 || bottom > 0 || left > 0 || right > 0 else {
            return nil
        }

        // Enforce minimum retained width and height (>= 60%).
        let maxTrim = 1.0 - minRetainedFraction
        let totalX = left + right
        if totalX > maxTrim {
            let scale = maxTrim / totalX
            left *= scale
            right *= scale
        }
        let totalY = top + bottom
        if totalY > maxTrim {
            let scale = maxTrim / totalY
            top *= scale
            bottom *= scale
        }

        let finalW = max(minRetainedFraction, 1.0 - left - right)
        let finalH = max(minRetainedFraction, 1.0 - top - bottom)
        let finalX = max(0, min(left, 1.0 - finalW))
        let finalY = max(0, min(top, 1.0 - finalH))

        // Guard against cropping dark/night scenes (including small bright subjects like a moon/stars on a dark sky).
        if kind == .dark {
            let rawW = Double(width - insets.left - insets.right) / Double(width)
            let rawH = Double(height - insets.top - insets.bottom) / Double(height)
            guard rawW >= 0.30 && rawH >= 0.30 else {
                return nil
            }

            let cx0 = max(0, min(width - 1, Int((finalX * CGFloat(width)).rounded(.down))))
            let cy0 = max(0, min(height - 1, Int((finalY * CGFloat(height)).rounded(.down))))
            let cx1 = max(cx0 + 1, min(width, Int(((finalX + finalW) * CGFloat(width)).rounded(.up))))
            let cy1 = max(cy0 + 1, min(height, Int(((finalY + finalH) * CGFloat(height)).rounded(.up))))
            if isLikelyDarkScene(pixels: pixels, width: width, x0: cx0, y0: cy0, x1: cx1, y1: cy1) {
                return nil
            }
            // Require either an opposing pair of dark borders or a very stark pure-black border
            // with bright interior content to avoid nibbling dark sky/ground on one edge.
            let hasOpposingPair = (top > 0 && bottom > 0) || (left > 0 && right > 0)
            if !hasOpposingPair {
                let stats = interiorStats(pixels: pixels, width: width, x0: cx0, y0: cy0, x1: cx1, y1: cy1)
                let borderIsPureBlack = maxBorderLuminance(
                    pixels: pixels,
                    width: width,
                    height: height,
                    insets: insets,
                    top: top > 0,
                    bottom: bottom > 0,
                    left: left > 0,
                    right: right > 0
                ) <= 10
                guard borderIsPureBlack && stats.mean >= 80.0 else {
                    return nil
                }
            }
        }

        return CGRect(x: finalX, y: finalY, width: finalW, height: finalH)
    }

    private static func scanMargins(
        pixels: [UInt8],
        width: Int,
        height: Int,
        kind: BorderKind
    ) -> MarginInsets {
        var top = 0
        while top < height && isUniformBackgroundRow(pixels, width: width, y: top, kind: kind) {
            top += 1
        }
        var bottom = 0
        while bottom < height - top && isUniformBackgroundRow(pixels, width: width, y: height - 1 - bottom, kind: kind) {
            bottom += 1
        }

        // Restrict column scan to the vertical band after trimming top/bottom.
        let yStart = top
        let yEnd = height - bottom
        var left = 0
        while left < width && isUniformBackgroundColumn(pixels, width: width, x: left, yStart: yStart, yEnd: yEnd, kind: kind) {
            left += 1
        }
        var right = 0
        while right < width - left && isUniformBackgroundColumn(pixels, width: width, x: width - 1 - right, yStart: yStart, yEnd: yEnd, kind: kind) {
            right += 1
        }

        return MarginInsets(top: top, bottom: bottom, left: left, right: right)
    }

    private static func isUniformBackgroundRow(
        _ pixels: [UInt8],
        width: Int,
        y: Int,
        kind: BorderKind
    ) -> Bool {
        let rowOffset = y * width
        let maxOutliers = Int(floor(Double(width) * maxOutlierFraction))
        var outliers = 0
        for x in 0..<width {
            if !kind.isBackground(pixels[rowOffset + x]) {
                outliers += 1
                if outliers > maxOutliers {
                    return false
                }
            }
        }
        return true
    }

    private static func isUniformBackgroundColumn(
        _ pixels: [UInt8],
        width: Int,
        x: Int,
        yStart: Int,
        yEnd: Int,
        kind: BorderKind
    ) -> Bool {
        let span = yEnd - yStart
        guard span > 0 else { return true }
        let maxOutliers = Int(floor(Double(span) * maxOutlierFraction))
        var outliers = 0
        for y in yStart..<yEnd {
            if !kind.isBackground(pixels[y * width + x]) {
                outliers += 1
                if outliers > maxOutliers {
                    return false
                }
            }
        }
        return true
    }

    private static func interiorStats(
        pixels: [UInt8],
        width: Int,
        x0: Int,
        y0: Int,
        x1: Int,
        y1: Int
    ) -> (mean: Double, darkFraction: Double) {
        var sum: Double = 0
        var darkCount = 0
        var count = 0
        for y in y0..<y1 {
            let rowOffset = y * width
            for x in x0..<x1 {
                let lum = pixels[rowOffset + x]
                sum += Double(lum)
                if lum <= 35 {
                    darkCount += 1
                }
                count += 1
            }
        }
        guard count > 0 else { return (0, 1) }
        return (sum / Double(count), Double(darkCount) / Double(count))
    }

    private static func isLikelyDarkScene(
        pixels: [UInt8],
        width: Int,
        x0: Int,
        y0: Int,
        x1: Int,
        y1: Int
    ) -> Bool {
        let stats = interiorStats(pixels: pixels, width: width, x0: x0, y0: y0, x1: x1, y1: y1)
        return stats.mean < darkSceneMinInteriorMean || stats.darkFraction > darkSceneMaxInteriorDarkFraction
    }

    private static func maxBorderLuminance(
        pixels: [UInt8],
        width: Int,
        height: Int,
        insets: MarginInsets,
        top: Bool,
        bottom: Bool,
        left: Bool,
        right: Bool
    ) -> UInt8 {
        var sum = 0
        var count = 0
        if top && insets.top > 0 {
            for x in 0..<width { sum += Int(pixels[x]); count += 1 }
        }
        if bottom && insets.bottom > 0 {
            let rowOffset = (height - 1) * width
            for x in 0..<width { sum += Int(pixels[rowOffset + x]); count += 1 }
        }
        if left && insets.left > 0 {
            for y in 0..<height { sum += Int(pixels[y * width]); count += 1 }
        }
        if right && insets.right > 0 {
            for y in 0..<height { sum += Int(pixels[y * width + (width - 1)]); count += 1 }
        }
        guard count > 0 else { return 255 }
        return UInt8(sum / count)
    }
}
