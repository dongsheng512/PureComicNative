import AppKit
import CoreGraphics
import DesignSystem
@testable import Reader
import Testing

@Suite("ReaderCanvasMath Tests")
struct ReaderCanvasMathTests {
    @Test("targetDecodeMaxPixel applies sharpness floors, zoom scaling, double spread scaling, and 6144 cap")
    func targetDecodeResolution() {
        #expect(ReaderCanvasMath.targetDecodeMaxPixel(viewportMaxPixel: 1200, zoomScale: 1.0, isEnhanced: false) == 1800)
        #expect(ReaderCanvasMath.targetDecodeMaxPixel(viewportMaxPixel: 1600, zoomScale: 1.0, isEnhanced: true) == 2400)

        // Double spread unzoomed uses tighter per-page budget
        let doubleOrig = ReaderCanvasMath.targetDecodeMaxPixel(
            viewportMaxPixel: 2400, zoomScale: 1.0, isEnhanced: false, isDoubleSpread: true
        )
        #expect(doubleOrig == 2400 * 0.78)
        let doubleEnhFloor = ReaderCanvasMath.targetDecodeMaxPixel(
            viewportMaxPixel: 1600, zoomScale: 1.0, isEnhanced: true, isDoubleSpread: true
        )
        #expect(doubleEnhFloor == 1800)
        // Zoomed double spread restores full high-res budget
        let doubleZoomed = ReaderCanvasMath.targetDecodeMaxPixel(
            viewportMaxPixel: 2400, zoomScale: 2.0, isEnhanced: false, isDoubleSpread: true
        )
        #expect(doubleZoomed == 5520)

        let zoomed = ReaderCanvasMath.targetDecodeMaxPixel(viewportMaxPixel: 2400, zoomScale: 2.0, isEnhanced: false)
        #expect(zoomed == 5520)

        let capped = ReaderCanvasMath.targetDecodeMaxPixel(viewportMaxPixel: 4000, zoomScale: 3.0, isEnhanced: true)
        #expect(capped == 6144)
    }

    @Test("ImageIODecoder compacts strict grayscale to 8-bit while preserving color and yellowed tint")
    func imageIODecoderGrayscaleCompaction() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("purecomic-gray-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func writeRGBImage(name: String, r: UInt8, g: UInt8, b: UInt8) throws -> URL {
            let w = 128, h = 128
            var px = [UInt8](repeating: 255, count: w * h * 4)
            for i in 0..<(w * h) {
                px[i * 4 + 0] = r
                px[i * 4 + 1] = g
                px[i * 4 + 2] = b
                px[i * 4 + 3] = 255
            }
            let cs = CGColorSpaceCreateDeviceRGB()
            let ctx = CGContext(
                data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: cs, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            let cg = ctx.makeImage()!
            let url = dir.appendingPathComponent(name)
            let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, cg, nil)
            CGImageDestinationFinalize(dest)
            return url
        }

        let grayURL = try writeRGBImage(name: "gray.png", r: 180, g: 180, b: 180)
        let tintedURL = try writeRGBImage(name: "tinted.png", r: 245, g: 238, b: 222)
        let colorURL = try writeRGBImage(name: "color.png", r: 220, g: 60, b: 80)

        let grayCG = try #require(ImageIODecoder.decodeThumbnailCGImage(url: grayURL, maxPixelSize: 128))
        #expect(grayCG.bitsPerPixel == 8)

        let tintedCG = try #require(ImageIODecoder.decodeThumbnailCGImage(url: tintedURL, maxPixelSize: 128))
        #expect(tintedCG.bitsPerPixel > 8)

        let colorCG = try #require(ImageIODecoder.decodeThumbnailCGImage(url: colorURL, maxPixelSize: 128))
        #expect(colorCG.bitsPerPixel > 8)

        // Repeated owned decodes must succeed cleanly and reclaim idle malloc pages
        for _ in 0..<20 {
            let owned = ImageIODecoder.decodeThumbnailCGImage(url: colorURL, maxPixelSize: 128)
            #expect(owned != nil)
        }
        MemoryPressureHelper.reclaimMallocPages()
    }

    @Test("recommendedSubsampleFactor picks conservative JPEG DCT factors")
    func recommendedSubsampleFactorThresholds() {
        #expect(ImageIODecoder.recommendedSubsampleFactor(naturalMaxPixel: 0, targetMaxPixel: 1800) == 1)
        #expect(ImageIODecoder.recommendedSubsampleFactor(naturalMaxPixel: 1800, targetMaxPixel: 0) == 1)
        #expect(ImageIODecoder.recommendedSubsampleFactor(naturalMaxPixel: 2400, targetMaxPixel: 1800) == 1)
        #expect(ImageIODecoder.recommendedSubsampleFactor(naturalMaxPixel: 3400, targetMaxPixel: 1800) == 1)
        #expect(ImageIODecoder.recommendedSubsampleFactor(naturalMaxPixel: 3800, targetMaxPixel: 1800) == 2)
        #expect(ImageIODecoder.recommendedSubsampleFactor(naturalMaxPixel: 7000, targetMaxPixel: 1800) == 4)
        #expect(ImageIODecoder.recommendedSubsampleFactor(naturalMaxPixel: 14000, targetMaxPixel: 1800) == 8)
    }

    @Test("decodePageCGImage handles upright JPEG subsampling, PNG, and EXIF orientation fallback")
    func decodePageCGImagePaths() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("purecomic-page-decode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeSolidCGImage(width: Int, height: Int) -> CGImage {
            var px = [UInt8](repeating: 200, count: width * height * 4)
            let cs = CGColorSpaceCreateDeviceRGB()
            let ctx = CGContext(
                data: &px, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: cs, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            return ctx.makeImage()!
        }

        func writeImage(
            name: String,
            type: String,
            width: Int,
            height: Int,
            orientation: Int? = nil
        ) throws -> URL {
            let url = dir.appendingPathComponent(name)
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil))
            var props: [CFString: Any] = [:]
            if let orientation {
                props[kCGImagePropertyOrientation] = orientation
            }
            CGImageDestinationAddImage(
                dest,
                makeSolidCGImage(width: width, height: height),
                props.isEmpty ? nil : (props as CFDictionary)
            )
            #expect(CGImageDestinationFinalize(dest))
            return url
        }

        let jpegURL = try writeImage(name: "upright.jpg", type: "public.jpeg", width: 800, height: 400)
        let fullJPEG = try #require(ImageIODecoder.decodePageCGImage(url: jpegURL, maxPixelSize: 800))
        #expect(fullJPEG.width == 800 && fullJPEG.height == 400)

        let subJPEG = try #require(ImageIODecoder.decodePageCGImage(url: jpegURL, maxPixelSize: 200))
        #expect(max(subJPEG.width, subJPEG.height) <= 400)

        let pngURL = try writeImage(name: "upright.png", type: "public.png", width: 320, height: 240)
        let decodedPNG = try #require(ImageIODecoder.decodePageCGImage(url: pngURL, maxPixelSize: 800))
        #expect(decodedPNG.width == 320 && decodedPNG.height == 240)

        let rotatedURL = try writeImage(
            name: "rotated.jpg",
            type: "public.jpeg",
            width: 200,
            height: 100,
            orientation: 6
        )
        let rotated = try #require(ImageIODecoder.decodePageCGImage(url: rotatedURL, maxPixelSize: 400))
        #expect(rotated.width == 100 && rotated.height == 200)
    }

    @Test("materializeOwnedCGImage preserves color for 8-bit indexed images while compacting gray indexed")
    func materializeOwnedPreservesIndexedColor() throws {
        func makeIndexedImage(colorTable: [UInt8]) throws -> CGImage {
            let base = CGColorSpaceCreateDeviceRGB()
            let indexed = try #require(
                colorTable.withUnsafeBufferPointer { buf in
                    CGColorSpace(
                        indexedBaseSpace: base,
                        last: (colorTable.count / 3) - 1,
                        colorTable: buf.baseAddress!
                    )
                }
            )
            let w = 16, h = 16
            let indices = [UInt8](repeating: 1, count: w * h)
            let provider = try #require(CGDataProvider(data: Data(indices) as CFData))
            return try #require(
                CGImage(
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bitsPerPixel: 8,
                    bytesPerRow: w,
                    space: indexed,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                    provider: provider,
                    decode: nil,
                    shouldInterpolate: false,
                    intent: .defaultIntent
                )
            )
        }

        let colorIndexed = try makeIndexedImage(colorTable: [
            255, 255, 255,
            230, 40, 60
        ])
        let colorOut = try #require(ImageIODecoder.materializeOwnedCGImage(colorIndexed, compactGrayscale: true))
        #expect(colorOut.bitsPerPixel > 8)
        #expect(colorOut.colorSpace?.model != .monochrome)

        let grayIndexed = try makeIndexedImage(colorTable: [
            255, 255, 255,
            120, 120, 120
        ])
        let grayOut = try #require(ImageIODecoder.materializeOwnedCGImage(grayIndexed, compactGrayscale: true))
        #expect(grayOut.bitsPerPixel == 8)
        #expect(grayOut.colorSpace?.model == .monochrome)
    }

    @Test("clampedPanOffset zeroes when content fits and clamps symmetrically on overflow")
    func clampedPan() {
        let fit = ReaderCanvasMath.clampedPanOffset(
            CGPoint(x: 120, y: -80),
            contentSize: CGSize(width: 800, height: 600),
            viewportSize: CGSize(width: 1000, height: 800)
        )
        #expect(fit == .zero)

        let overflow = ReaderCanvasMath.clampedPanOffset(
            CGPoint(x: 400, y: -350),
            contentSize: CGSize(width: 1400, height: 1000),
            viewportSize: CGSize(width: 1000, height: 800)
        )
        #expect(overflow == CGPoint(x: 200, y: -100))
    }

    @Test("doubleClickZoomPan shifts toward clicked quadrant and respects clamp limits")
    func doubleClickPan() {
        let pan = ReaderCanvasMath.doubleClickZoomPan(
            clickPoint: CGPoint(x: 900, y: 700),
            viewportSize: CGSize(width: 1000, height: 800),
            baseContentSize: CGSize(width: 800, height: 700),
            targetZoom: 1.8
        )
        #expect(pan.x < 0)
        #expect(pan.y < 0)
        // maxX = (800*1.8 - 1000)/2 = 220, maxY = (700*1.8 - 800)/2 = 230
        #expect(pan.x >= -220)
        #expect(pan.y >= -230)
    }

    @Test("ReaderDisplayStyle defaults and ReaderBgId presets")
    func displayStyleAndBgPresets() {
        #expect(ReaderDisplayStyle.allCases == [.native, .book, .gallery])
        #expect(ReaderBgId.allCases.count == 5)
        #expect(ReaderBgId.black.onDark && ReaderBgId.dark.onDark)
        #expect(!ReaderBgId.softGray.onDark && !ReaderBgId.white.onDark && !ReaderBgId.sepia.onDark)

        let prev = ReaderPrefsStore.loadDisplayStyle()
        ReaderPrefsStore.saveDisplayStyle(.gallery)
        #expect(ReaderPrefsStore.loadDisplayStyle() == .gallery)
        ReaderPrefsStore.saveDisplayStyle(.book)
        #expect(ReaderPrefsStore.loadDisplayStyle() == .book)
        ReaderPrefsStore.saveDisplayStyle(prev)
    }

    @Test("ReaderNavigation.parseJumpPage parses, clamps, and rejects invalid input")
    func parseJumpPage() {
        #expect(ReaderNavigation.parseJumpPage("1", totalPages: 50) == 0)
        #expect(ReaderNavigation.parseJumpPage(" 12 ", totalPages: 50) == 11)
        #expect(ReaderNavigation.parseJumpPage("999", totalPages: 50) == 49)
        #expect(ReaderNavigation.parseJumpPage("0", totalPages: 50) == nil)
        #expect(ReaderNavigation.parseJumpPage("-3", totalPages: 50) == nil)
        #expect(ReaderNavigation.parseJumpPage("abc", totalPages: 50) == nil)
        #expect(ReaderNavigation.parseJumpPage("5", totalPages: 0) == nil)
    }

    @MainActor
    @Test("Double-click zoom anchor is preserved across zoomScale update before layout")
    func doubleClickZoomAnchorPreservedAcrossLayout() {
        let view = ReaderCanvasNSView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        let img = NSImage(size: NSSize(width: 100, height: 100))
        view.images = [img]
        view.zoomScale = 1.0
        view.layoutCanvasLayers()
        #expect(view.currentPanOffsetForTesting == .zero)

        let clickPt = CGPoint(x: 340, y: 320)
        let targetZoom: CGFloat = 1.8
        view.applyDoubleClickZoomAnchor(point: clickPt, targetZoom: targetZoom)
        // Simulate SwiftUI updateNSView setting zoomScale before layoutCanvasLayers runs.
        view.zoomScale = targetZoom
        view.layoutCanvasLayers()

        let expected = ReaderCanvasMath.doubleClickZoomPan(
            clickPoint: clickPt,
            viewportSize: CGSize(width: 400, height: 400),
            baseContentSize: CGSize(width: 400, height: 400),
            targetZoom: targetZoom
        )
        #expect(view.currentPanOffsetForTesting != .zero)
        #expect(view.currentPanOffsetForTesting == expected)
    }

    @MainActor
    @Test("ReaderKeyboardGuard identifies text input responders")
    func keyboardGuardDetectsTextResponders() {
        #expect(ReaderKeyboardGuard.isTextInputResponder(nil) == false)
        #expect(ReaderKeyboardGuard.isTextInputResponder(NSView()) == false)
        #expect(ReaderKeyboardGuard.isTextInputResponder(NSTextField()) == true)
        #expect(ReaderKeyboardGuard.isTextInputResponder(NSTextView()) == true)
    }
}
