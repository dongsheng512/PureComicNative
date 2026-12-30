import CoreGraphics
import Foundation
import Reader
import Testing

@Suite("Wide Spread Navigation Tests")
struct WideSpreadNavigationTests {
    @Test("Wide spread in middle of double-page book stands alone and re-pairs cleanly")
    func wideSpreadInMiddle() {
        let wide: Set<Int> = [2]
        let spreads = ReaderNavigation.buildSpreads(total: 7, coverOffset: false, widePages: wide)
        #expect(spreads == [[0, 1], [2], [3, 4], [5, 6]])

        #expect(ReaderNavigation.alignIndex(2, spread: .double, total: 7, coverOffset: false, widePages: wide) == 2)
        #expect(ReaderNavigation.visiblePageIndexes(index: 2, spread: .double, total: 7, coverOffset: false, widePages: wide) == [2])
        #expect(ReaderNavigation.alignIndex(4, spread: .double, total: 7, coverOffset: false, widePages: wide) == 3)
        #expect(ReaderNavigation.visiblePageIndexes(index: 4, spread: .double, total: 7, coverOffset: false, widePages: wide) == [3, 4])

        // Single mode ignores widePages and returns the individual page.
        #expect(ReaderNavigation.visiblePageIndexes(index: 4, spread: .single, total: 7, coverOffset: false, widePages: wide) == [4])
        #expect(ReaderNavigation.stepIndex(index: 2, dir: 1, spread: .single, total: 7, coverOffset: false, widePages: wide) == 3)
    }

    @Test("Cover offset with wide spread at page 0, page 1, page 2, and consecutive wide spreads")
    func coverOffsetAndWidePositions() {
        // Wide page at index 0
        #expect(ReaderNavigation.buildSpreads(total: 6, coverOffset: true, widePages: [0]) == [[0], [1, 2], [3, 4], [5]])

        // Wide page at index 1 (right after cover)
        #expect(ReaderNavigation.buildSpreads(total: 6, coverOffset: true, widePages: [1]) == [[0], [1], [2, 3], [4, 5]])

        // Wide page at index 2 (leaves page 1 solo before wide page)
        #expect(ReaderNavigation.buildSpreads(total: 6, coverOffset: true, widePages: [2]) == [[0], [1], [2], [3, 4], [5]])

        // Consecutive wide spreads in the middle
        #expect(ReaderNavigation.buildSpreads(total: 8, coverOffset: true, widePages: [2, 3, 4]) == [[0], [1], [2], [3], [4], [5, 6], [7]])
        #expect(ReaderNavigation.buildSpreads(total: 7, coverOffset: false, widePages: [1, 2]) == [[0], [1], [2], [3, 4], [5, 6]])
    }

    @Test("Forward and backward stepIndex round-trip consistency across all spreads")
    func stepIndexRoundTrip() {
        let configs: [(total: Int, coverOffset: Bool, wide: Set<Int>)] = [
            (7, false, [2]),
            (8, false, [0, 3, 4, 7]),
            (6, true, [0]),
            (6, true, [1]),
            (6, true, [2]),
            (10, true, [2, 3, 6]),
            (9, false, []),
        ]

        for config in configs {
            let spreads = ReaderNavigation.buildSpreads(
                total: config.total,
                coverOffset: config.coverOffset,
                widePages: config.wide
            )
            let expectedStarts = spreads.map { $0[0] }

            // Walk forward from 0 to end
            var forward: [Int] = [expectedStarts[0]]
            var cur = 0
            for _ in 0..<(spreads.count - 1) {
                let next = ReaderNavigation.stepIndex(
                    index: cur,
                    dir: 1,
                    spread: .double,
                    total: config.total,
                    coverOffset: config.coverOffset,
                    widePages: config.wide
                )
                #expect(next > cur)
                forward.append(next)
                cur = next
            }
            #expect(forward == expectedStarts)

            // Stepping past end stays on last spread
            let stayEnd = ReaderNavigation.stepIndex(
                index: cur,
                dir: 1,
                spread: .double,
                total: config.total,
                coverOffset: config.coverOffset,
                widePages: config.wide
            )
            #expect(stayEnd == expectedStarts.last)

            // Walk backward from end to 0
            var backward: [Int] = [cur]
            for _ in 0..<(spreads.count - 1) {
                let prev = ReaderNavigation.stepIndex(
                    index: cur,
                    dir: -1,
                    spread: .double,
                    total: config.total,
                    coverOffset: config.coverOffset,
                    widePages: config.wide
                )
                #expect(prev < cur)
                backward.append(prev)
                cur = prev
            }
            #expect(backward.reversed() == expectedStarts)

            // Stepping before start stays on page 0
            let stayStart = ReaderNavigation.stepIndex(
                index: 0,
                dir: -1,
                spread: .double,
                total: config.total,
                coverOffset: config.coverOffset,
                widePages: config.wide
            )
            #expect(stayStart == 0)

            // Every page index inside a spread aligns to the same spread leading index
            for spread in spreads {
                for page in spread {
                    #expect(
                        ReaderNavigation.alignIndex(
                            page,
                            spread: .double,
                            total: config.total,
                            coverOffset: config.coverOffset,
                            widePages: config.wide
                        ) == spread[0]
                    )
                    #expect(
                        ReaderNavigation.visiblePageIndexes(
                            index: page,
                            spread: .double,
                            total: config.total,
                            coverOffset: config.coverOffset,
                            widePages: config.wide
                        ) == spread
                    )
                }
            }
        }
    }
}

@Suite("MarginCropAnalyzer Tests")
struct MarginCropAnalyzerTests {
    private func makeRGBAImage(
        width: Int,
        height: Int,
        fill: (Int, Int) -> (UInt8, UInt8, UInt8)
    ) throws -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b) = fill(x, y)
                let off = (y * width + x) * 4
                bytes[off] = r
                bytes[off + 1] = g
                bytes[off + 2] = b
                bytes[off + 3] = 255
            }
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let image = bytes.withUnsafeMutableBytes { buf -> CGImage? in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width * 4,
                      space: cs,
                      bitmapInfo: bitmapInfo
                  ) else { return nil }
            return ctx.makeImage()
        }
        return try #require(image)
    }

    @Test("Detects uniform white margins with asymmetric top/bottom thickness")
    func detectsWhiteMargins() throws {
        let w = 200
        let h = 200
        // Asymmetric margins: top 12% (24px), bottom 4% (8px), left 10% (20px), right 10% (20px)
        let img = try makeRGBAImage(width: w, height: h) { x, y in
            if x >= 20 && x < 180 && y >= 24 && y < 192 {
                // Checkerboard comic panel content
                let dark = ((x / 10) + (y / 10)) % 2 == 0
                return dark ? (30, 30, 30) : (200, 200, 200)
            }
            return (255, 255, 255)
        }

        let rect = MarginCropAnalyzer.detectContentRect(in: img)
        #expect(abs(rect.origin.x - 0.10) < 0.02)
        #expect(abs(rect.origin.y - 0.12) < 0.02)
        #expect(abs(rect.size.width - 0.80) < 0.03)
        #expect(abs(rect.size.height - 0.84) < 0.03)
    }

    @Test("Detects uniform black scanner borders around bright comic page")
    func detectsBlackBorders() throws {
        let w = 200
        let h = 200
        // Black borders: 10% on each side
        let img = try makeRGBAImage(width: w, height: h) { x, y in
            if x >= 20 && x < 180 && y >= 20 && y < 180 {
                // Typical bright comic interior with dark ink lines
                let isLine = (x % 24 == 0) || (y % 24 == 0)
                return isLine ? (20, 20, 20) : (245, 245, 245)
            }
            return (4, 4, 4)
        }

        let rect = MarginCropAnalyzer.detectContentRect(in: img)
        #expect(abs(rect.origin.x - 0.10) < 0.02)
        #expect(abs(rect.origin.y - 0.10) < 0.02)
        #expect(abs(rect.size.width - 0.80) < 0.03)
        #expect(abs(rect.size.height - 0.80) < 0.03)
    }

    @Test("Leaves full-bleed artwork unchanged")
    func preservesFullBleed() throws {
        let img = try makeRGBAImage(width: 200, height: 200) { x, y in
            let r = UInt8((x * 220) / 200 + 20)
            let g = UInt8((y * 180) / 200 + 30)
            let b = UInt8(((x + y) % 100) + 60)
            return (r, g, b)
        }

        let rect = MarginCropAnalyzer.detectContentRect(in: img)
        #expect(rect == MarginCropAnalyzer.fullRect)
    }

    @Test("Leaves dark night scene unchanged")
    func preservesDarkNightScene() throws {
        let img = try makeRGBAImage(width: 200, height: 200) { x, y in
            // Dark sky background around moon & stars in the center
            let dx = x - 100
            let dy = y - 100
            if dx * dx + dy * dy <= 18 * 18 {
                return (235, 235, 210)
            }
            if (x == 70 && y == 65) || (x == 135 && y == 72) || (x == 118 && y == 140) {
                return (255, 255, 240)
            }
            return (10, 12, 18)
        }

        let rect = MarginCropAnalyzer.detectContentRect(in: img)
        #expect(rect == MarginCropAnalyzer.fullRect)
    }

    @Test("Clamps excessive margins to preserve at least 60% width and height")
    func clampsExcessiveMargins() throws {
        let w = 200
        let h = 200
        // Content only occupies central 30% x 30% (70..130)
        let img = try makeRGBAImage(width: w, height: h) { x, y in
            if x >= 70 && x < 130 && y >= 70 && y < 130 {
                return ((x + y) % 2 == 0) ? (30, 30, 30) : (220, 220, 220)
            }
            return (255, 255, 255)
        }

        let rect = MarginCropAnalyzer.detectContentRect(in: img)
        #expect(rect.size.width >= 0.60)
        #expect(rect.size.height >= 0.60)
        #expect(rect.origin.x >= 0 && rect.maxX <= 1.0001)
        #expect(rect.origin.y >= 0 && rect.maxY <= 1.0001)

        // Excessive black borders (25% each side around bright 50% x 50% panel) also clamp to >= 60%
        let blackExcessive = try makeRGBAImage(width: w, height: h) { x, y in
            if x >= 50 && x < 150 && y >= 50 && y < 150 {
                return (240, 240, 240)
            }
            return (0, 0, 0)
        }
        let blackRect = MarginCropAnalyzer.detectContentRect(in: blackExcessive)
        #expect(blackRect.size.width >= 0.60)
        #expect(blackRect.size.height >= 0.60)
        #expect(blackRect.origin.x > 0.15)
        #expect(blackRect.origin.y > 0.15)
    }

    @Test("Returns fullRect for negligible margins and tiny images")
    func negligibleAndTiny() throws {
        // 1% margin on all sides (2px of 200px) < 1.5% threshold
        let negligible = try makeRGBAImage(width: 200, height: 200) { x, y in
            if x >= 2 && x < 198 && y >= 2 && y < 198 {
                return (80, 90, 100)
            }
            return (255, 255, 255)
        }
        #expect(MarginCropAnalyzer.detectContentRect(in: negligible) == MarginCropAnalyzer.fullRect)

        // Tiny image (< 32px)
        let tiny = try makeRGBAImage(width: 16, height: 16) { x, y in
            if x >= 4 && x < 12 && y >= 4 && y < 12 {
                return (20, 20, 20)
            }
            return (255, 255, 255)
        }
        #expect(MarginCropAnalyzer.detectContentRect(in: tiny) == MarginCropAnalyzer.fullRect)
    }

    @Test("Cropping produces expected pixel dimensions and returns original for fullRect")
    func croppingDimensions() throws {
        let img = try makeRGBAImage(width: 400, height: 200) { x, y in
            return (UInt8(x % 256), UInt8(y % 256), 128)
        }

        let unchanged = try #require(MarginCropAnalyzer.cropping(img, toNormalizedRect: MarginCropAnalyzer.fullRect))
        #expect(unchanged === img)

        let cropped = try #require(
            MarginCropAnalyzer.cropping(img, toNormalizedRect: CGRect(x: 0.1, y: 0.15, width: 0.8, height: 0.7))
        )
        #expect(cropped.width == 320)
        #expect(cropped.height == 140)
    }
}
