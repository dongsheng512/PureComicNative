import AppKit
import CoreGraphics
import Foundation
@testable import Reader
import Testing

@Suite("BookContentClassifier Tests")
struct BookContentClassifierTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("purecomic-classifier-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writePng(
        width: Int = 128,
        height: Int = 128,
        to url: URL,
        draw: (NSGraphicsContext, NSRect) -> Void
    ) throws {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        let ctx = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.current = ctx
        draw(ctx, NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        let data = rep.representation(using: .png, properties: [:])!
        try data.write(to: url)
    }

    @Test("Pure grayscale page classifies as monochrome")
    func pureGrayscaleIsMonochrome() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("gray.png")
        try writePng(to: url) { _, rect in
            NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1).setFill()
            rect.fill()
            NSColor(srgbRed: 0.12, green: 0.12, blue: 0.12, alpha: 1).setFill()
            NSRect(x: 16, y: 16, width: 96, height: 24).fill()
            NSColor(srgbRed: 0.55, green: 0.55, blue: 0.55, alpha: 1).setFill()
            NSRect(x: 16, y: 56, width: 64, height: 48).fill()
        }
        #expect(BookContentClassifier.classify(urls: [url]) == .monochrome)
    }

    @Test("Lightly yellowed vintage scan classifies as monochrome")
    func yellowedVintageScanIsMonochrome() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("yellowed.png")
        try writePng(to: url) { _, rect in
            // Warm aged paper #EFE4CE with dark sepia-gray ink
            NSColor(srgbRed: 0xEF / 255.0, green: 0xE4 / 255.0, blue: 0xCE / 255.0, alpha: 1).setFill()
            rect.fill()
            NSColor(srgbRed: 0.18, green: 0.16, blue: 0.14, alpha: 1).setFill()
            NSRect(x: 12, y: 12, width: 104, height: 18).fill()
            NSRect(x: 20, y: 42, width: 32, height: 70).fill()
            NSColor(srgbRed: 0xD8 / 255.0, green: 0xC8 / 255.0, blue: 0xA8 / 255.0, alpha: 1).setFill()
            NSRect(x: 64, y: 42, width: 48, height: 70).fill()
        }
        #expect(BookContentClassifier.classify(urls: [url]) == .monochrome)
    }

    @Test("Colorful illustration page classifies as color")
    func colorfulPageIsColor() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("color.png")
        try writePng(to: url) { _, rect in
            NSColor(srgbRed: 0.20, green: 0.60, blue: 0.90, alpha: 1).setFill()
            rect.fill()
            NSColor(srgbRed: 0.92, green: 0.35, blue: 0.45, alpha: 1).setFill()
            NSRect(x: 20, y: 20, width: 50, height: 50).fill()
            NSColor(srgbRed: 0.30, green: 0.80, blue: 0.40, alpha: 1).setFill()
            NSRect(x: 60, y: 60, width: 50, height: 50).fill()
        }
        #expect(BookContentClassifier.classify(urls: [url]) == .color)
    }

    @Test("B&W page with small red stamp classifies as color")
    func bwWithRedStampIsColor() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let grayUrl = dir.appendingPathComponent("gray.png")
        let stampUrl = dir.appendingPathComponent("stamp.png")
        try writePng(to: grayUrl) { _, rect in
            NSColor.white.setFill()
            rect.fill()
            NSColor.black.setFill()
            NSRect(x: 10, y: 10, width: 108, height: 10).fill()
        }
        try writePng(to: stampUrl) { _, rect in
            NSColor.white.setFill()
            rect.fill()
            NSColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1).setFill()
            NSRect(x: 12, y: 12, width: 104, height: 14).fill()
            NSRect(x: 12, y: 40, width: 80, height: 48).fill()
            // Small red seal (~2.5% of image area)
            NSColor(srgbRed: 0.85, green: 0.15, blue: 0.15, alpha: 1).setFill()
            NSRect(x: 92, y: 92, width: 20, height: 20).fill()
        }
        #expect(BookContentClassifier.classify(urls: [stampUrl]) == .color)
        #expect(BookContentClassifier.classify(urls: [grayUrl, stampUrl]) == .color)
    }

    @Test("Missing or empty image inputs classify as unknown")
    func emptyOrMissingIsUnknown() {
        #expect(BookContentClassifier.classify(urls: []) == .unknown)
        #expect(BookContentClassifier.classify(urls: [URL(fileURLWithPath: "/nonexistent/page.png")]) == .unknown)
    }
}
