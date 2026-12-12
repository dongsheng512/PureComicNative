import Foundation
import Reader
import Testing

@Suite("SmartWindowFit Tests")
struct SmartWindowFitTests {
    @Test("Measure page content normalizes unequal double heights and estimates portrait cover")
    func measurePageContent() {
        let single = SmartWindowFitMath.measurePageContent(
            sizes: [ContentSize(width: 800, height: 1200)],
            spread: .single
        )
        #expect(single == ContentSize(width: 800, height: 1200))

        // Unequal heights: (600x1000) and (1200x2000) -> normalized to refH=2000 -> (1200 + 1200) x 2000
        let dbl = SmartWindowFitMath.measurePageContent(
            sizes: [ContentSize(width: 600, height: 1000), ContentSize(width: 1200, height: 2000)],
            spread: .double
        )
        #expect(dbl == ContentSize(width: 2400, height: 2000))

        // Portrait single cover doubles width when estimateDoubleFromSingle is true
        let estPortrait = SmartWindowFitMath.measurePageContent(
            sizes: [ContentSize(width: 700, height: 1000)],
            spread: .double,
            estimateDoubleFromSingle: true
        )
        #expect(estPortrait == ContentSize(width: 1400, height: 1000))

        // Landscape spread cover does not double width
        let estLandscape = SmartWindowFitMath.measurePageContent(
            sizes: [ContentSize(width: 1600, height: 1000)],
            spread: .double,
            estimateDoubleFromSingle: true
        )
        #expect(estLandscape == ContentSize(width: 1600, height: 1000))
    }

    @Test("Fitted window rect preserves aspect ratio, deducts chrome, and clamps inside visibleFrame")
    func fittedWindowRect() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let rect = SmartWindowFitMath.computeFittedWindowRect(
            content: ContentSize(width: 800, height: 1200),
            chromeHeight: 52,
            visibleFrame: visible,
            currentOrigin: CGPoint(x: 1300, y: 700),
            center: false
        )
        #expect(rect.maxX <= visible.maxX)
        #expect(rect.maxY <= visible.maxY)
        #expect(rect.minX >= visible.minX)
        #expect(rect.minY >= visible.minY)
        let contentH = rect.height - 52
        let ratio = rect.width / contentH
        #expect(abs(ratio - (800.0 / 1200.0)) < 0.02)
    }
}
