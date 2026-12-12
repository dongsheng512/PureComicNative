import CoreGraphics
import Foundation
import Reader
import Testing

@Suite("MetalInstantEnhancer Tests")
struct MetalInstantEnhancerTests {
    @Test("Enhances synthetic comic line art cleanly and rapidly")
    func enhancesLineArt() throws {
        let enhancer = MetalInstantEnhancer.shared
        guard enhancer.isAvailable else {
            return
        }

        let w = 1024
        let h = 1024
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        // Draw a soft gray anti-aliased vertical stroke at x = 511..513
        for y in 100..<900 {
            for dx in -2...2 {
                let x = 512 + dx
                let val: UInt8 = switch abs(dx) {
                case 0: 30
                case 1: 110
                default: 200
                }
                let off = (y * w + x) * 4
                rgba[off] = val
                rgba[off + 1] = val
                rgba[off + 2] = val
                rgba[off + 3] = 255
            }
        }

        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let cgIn = rgba.withUnsafeMutableBytes { buf -> CGImage? in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w * 4,
                      space: cs,
                      bitmapInfo: bitmapInfo
                  ) else { return nil }
            return ctx.makeImage()
        }
        let input = try #require(cgIn)

        // Warmup once, then measure
        _ = enhancer.enhance(cgImage: input)
        let t0 = CFAbsoluteTimeGetCurrent()
        let out = try #require(enhancer.enhance(cgImage: input))
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        #expect(out.width == w)
        #expect(out.height == h)
        #expect(elapsedMs < 150.0, "Expected fast Metal execution, got \(elapsedMs)ms")

        // Verify white paper stays white and line core stays dark/crisp
        var outBuf = [UInt8](repeating: 0, count: w * h * 4)
        outBuf.withUnsafeMutableBytes { buf in
            if let base = buf.baseAddress,
               let ctx = CGContext(
                   data: base,
                   width: w,
                   height: h,
                   bitsPerComponent: 8,
                   bytesPerRow: w * 4,
                   space: cs,
                   bitmapInfo: bitmapInfo
               ) {
                ctx.draw(out, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        let paperOff = (50 * w + 50) * 4
        #expect(outBuf[paperOff] >= 250)
        let coreOff = (500 * w + 512) * 4
        #expect(outBuf[coreOff] <= 30)
    }
}
