import AppKit
import CoreGraphics
@testable import Reader
import Testing

@Suite("ReaderCanvasMath Tests")
struct ReaderCanvasMathTests {
    @Test("targetDecodeMaxPixel applies sharpness floors, zoom scaling, and 6144 cap")
    func targetDecodeResolution() {
        #expect(ReaderCanvasMath.targetDecodeMaxPixel(viewportMaxPixel: 1200, zoomScale: 1.0, isEnhanced: false) == 1800)
        #expect(ReaderCanvasMath.targetDecodeMaxPixel(viewportMaxPixel: 1600, zoomScale: 1.0, isEnhanced: true) == 2400)

        let zoomed = ReaderCanvasMath.targetDecodeMaxPixel(viewportMaxPixel: 2400, zoomScale: 2.0, isEnhanced: false)
        #expect(zoomed == 5520)

        let capped = ReaderCanvasMath.targetDecodeMaxPixel(viewportMaxPixel: 4000, zoomScale: 3.0, isEnhanced: true)
        #expect(capped == 6144)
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
