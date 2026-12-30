import CoreGraphics
import Foundation
import Reader
import Testing

@Suite("MetalColorFilter Tests")
struct MetalFilterTests {
    private func makeRGBAImage(width: Int, height: Int, pixel: (Int, Int) -> (UInt8, UInt8, UInt8, UInt8)) throws -> CGImage {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b, a) = pixel(x, y)
                let off = (y * width + x) * 4
                rgba[off] = r
                rgba[off + 1] = g
                rgba[off + 2] = b
                rgba[off + 3] = a
            }
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let img = rgba.withUnsafeMutableBytes { buf -> CGImage? in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width * 4,
                      space: cs,
                      bitmapInfo: info
                  ) else { return nil }
            return ctx.makeImage()
        }
        return try #require(img)
    }

    private func makeGrayImage(width: Int, height: Int, value: UInt8) throws -> CGImage {
        var gray = [UInt8](repeating: value, count: width * height)
        let cs = CGColorSpaceCreateDeviceGray()
        let img = gray.withUnsafeMutableBytes { buf -> CGImage? in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width,
                      space: cs,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return nil }
            return ctx.makeImage()
        }
        return try #require(img)
    }

    private func readRGBA(_ image: CGImage) -> [UInt8] {
        let w = image.width
        let h = image.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        buf.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress,
               let ctx = CGContext(
                   data: base,
                   width: w,
                   height: h,
                   bitsPerComponent: 8,
                   bytesPerRow: w * 4,
                   space: cs,
                   bitmapInfo: info
               ) {
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        return buf
    }

    @Test("Identity filter returns original image without modifying pixels")
    func identityReturnsExactSameImage() throws {
        let enhancer = MetalInstantEnhancer.shared
        let input = try makeRGBAImage(width: 64, height: 48) { x, y in
            (UInt8(x * 3), UInt8(y * 4), 180, 255)
        }
        #expect(ReaderColorFilter.identity.isIdentity)

        let out = try #require(enhancer.applyColorFilter(cgImage: input, filter: .identity))
        #expect(out.width == input.width)
        #expect(out.height == input.height)
        #expect(out === input)
        #expect(readRGBA(out) == readRGBA(input))
    }

    @Test("Deyellow reduces R-B imbalance on yellowed paper pixels")
    func deyellowNeutralizesYellowedPaper() throws {
        let enhancer = MetalInstantEnhancer.shared
        guard enhancer.isAvailable else { return }

        let input = try makeRGBAImage(width: 32, height: 32) { _, _ in
            (245, 238, 210, 255)
        }
        let filter = ReaderColorFilter(deyellow: 1.0)
        #expect(!filter.isIdentity)

        let out = try #require(enhancer.applyColorFilter(cgImage: input, filter: filter))
        #expect(out.width == 32)
        #expect(out.height == 32)

        let px = readRGBA(out)
        let r = Int(px[0])
        let b = Int(px[2])
        let origDiff = 245 - 210
        let newDiff = abs(r - b)
        #expect(newDiff < origDiff / 2, "expected R-B imbalance to drop significantly, got R=\(r) B=\(b)")
    }

    @Test("Warm night filter reduces blue channel relative to red and outputs RGB for grayscale input")
    func warmNightReducesBlueAndOutputsRGB() throws {
        let enhancer = MetalInstantEnhancer.shared
        guard enhancer.isAvailable else { return }

        let input = try makeRGBAImage(width: 32, height: 32) { _, _ in
            (220, 220, 220, 255)
        }
        let out = try #require(enhancer.applyColorFilter(cgImage: input, filter: ReaderColorFilter(warmNight: 0.8)))
        #expect(out.width == 32)
        #expect(out.height == 32)
        let px = readRGBA(out)
        #expect(px[2] < px[0], "expected blue (\(px[2])) < red (\(px[0])) under warmNight")

        // Grayscale input with warmNight > 0 must promote output to RGB so warmth is visible.
        let grayInput = try makeGrayImage(width: 24, height: 24, value: 210)
        let grayOut = try #require(enhancer.applyColorFilter(cgImage: grayInput, filter: ReaderColorFilter(warmNight: 0.9)))
        #expect(grayOut.width == 24)
        #expect(grayOut.height == 24)
        #expect(grayOut.colorSpace?.model == .rgb)
        let gpx = readRGBA(grayOut)
        #expect(gpx[2] < gpx[0], "expected blue (\(gpx[2])) < red (\(gpx[0])) for grayscale warmNight output")
    }

    @Test("Contrast and gamma modify midtones predictably and preserve dimensions")
    func contrastAndGammaAdjustMidtones() throws {
        let enhancer = MetalInstantEnhancer.shared
        guard enhancer.isAvailable else { return }

        let input = try makeRGBAImage(width: 40, height: 20) { x, _ in
            if x < 20 {
                return (64, 64, 64, 255)
            } else {
                return (192, 192, 192, 255)
            }
        }
        let outContrast = try #require(enhancer.applyColorFilter(cgImage: input, filter: ReaderColorFilter(contrast: 1.3)))
        #expect(outContrast.width == 40)
        #expect(outContrast.height == 20)
        let cpx = readRGBA(outContrast)
        let darkOff = (10 * 40 + 5) * 4
        let lightOff = (10 * 40 + 30) * 4
        #expect(cpx[darkOff] < 64, "contrast > 1 should darken shadows, got \(cpx[darkOff])")
        #expect(cpx[lightOff] > 192, "contrast > 1 should brighten highlights, got \(cpx[lightOff])")

        let midInput = try makeRGBAImage(width: 20, height: 20) { _, _ in
            (128, 128, 128, 255)
        }
        let brighter = try #require(enhancer.applyColorFilter(cgImage: midInput, filter: ReaderColorFilter(gamma: 0.75)))
        let darker = try #require(enhancer.applyColorFilter(cgImage: midInput, filter: ReaderColorFilter(gamma: 1.35)))
        #expect(brighter.width == 20 && brighter.height == 20)
        #expect(darker.width == 20 && darker.height == 20)
        let bVal = readRGBA(brighter)[0]
        let dVal = readRGBA(darker)[0]
        #expect(bVal > 128, "gamma < 1 should brighten midtone, got \(bVal)")
        #expect(dVal < 128, "gamma > 1 should darken midtone, got \(dVal)")
    }
}
