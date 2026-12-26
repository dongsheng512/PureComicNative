import Foundation
import Reader
import Testing

@Suite("Webtoon & ReadingMode Tests")
struct WebtoonTests {
    @Test("Chapter index parsing and default webtoon heuristic")
    func webtoonDetection() {
        #expect(WebtoonDetect.chapterIndexFromName("Chapter 12/001.jpg") == 12)
        #expect(WebtoonDetect.chapterIndexFromName("ch_03/page1.png") == 3)
        #expect(WebtoonDetect.chapterIndexFromName("第5话/002.webp") == 5)
        #expect(WebtoonDetect.chapterIndexFromName("001.jpg") == nil)

        // Fewer than 8 pages => false
        let shortBook = (1...7).map { "ch1/00\($0).jpg" }
        #expect(!WebtoonDetect.shouldDefaultWebtoon(pageNames: shortBook))

        // Multi-chapter >= 8 pages => true
        let multiChapter = (1...5).map { "ch1/00\($0).jpg" } + (1...5).map { "ch2/00\($0).jpg" }
        #expect(WebtoonDetect.shouldDefaultWebtoon(pageNames: multiChapter))

        // Single chapter >= 8 pages => true
        let singleLongChapter = (1...8).map { "第1话/00\($0).jpg" }
        #expect(WebtoonDetect.shouldDefaultWebtoon(pageNames: singleLongChapter))
    }

    @Test("Strip column width caps at viewport, maxWidth, and 1:1 physical sharpness")
    func stripMath() {
        #expect(WebtoonStripMath.medianSample([10, 30]) == nil)
        #expect(WebtoonStripMath.medianSample([10, 30, 20]) == 20)
        #expect(WebtoonStripMath.medianSample([10, 40, 20, 30]) == 25)

        // naturalWidth 1200 at backingScale 2.0 => 600pt sharpness cap
        let w = WebtoonStripMath.stripColumnWidth(
            viewportWidth: 1200,
            maxWidth: 900,
            naturalWidth: 1200,
            backingScale: 2.0
        )
        #expect(w == 600)

        let prefetch = WebtoonStripMath.expandStripPrefetch(indexes: [3, 4], pageCount: 10, extra: 2)
        #expect(prefetch == [1, 2, 3, 4, 5, 6])

        let retention = WebtoonStripMath.retentionRange(
            visibleIndexes: [6, 7],
            fallbackCenter: 6,
            pageCount: 20,
            margin: 4
        )
        #expect(retention == 2...11)

        let clamped = WebtoonStripMath.retentionRange(
            visibleIndexes: [1],
            fallbackCenter: 1,
            pageCount: 4,
            margin: 4
        )
        #expect(clamped == 0...3)
    }

    @Test("ReadingModeChoice transitions preserve spread on webtoon and align on exit")
    func readingModeTransitions() {
        let toWebtoon = ReaderNavigation.readingModeTarget(
            choice: .webtoon,
            currentIndex: 5,
            total: 20,
            coverOffset: false
        )
        #expect(toWebtoon.view == .webtoon)
        #expect(toWebtoon.spread == nil)
        #expect(toWebtoon.index == 5)

        let toDouble = ReaderNavigation.readingModeTarget(
            choice: .double,
            currentIndex: 5,
            total: 20,
            coverOffset: false
        )
        #expect(toDouble.view == .page)
        #expect(toDouble.spread == .double)
        #expect(toDouble.index == 4)
    }
}
