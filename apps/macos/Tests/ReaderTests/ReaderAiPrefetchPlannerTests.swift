import Foundation
import Reader
import Testing

@Suite("ReaderAiPrefetchPlanner Tests")
struct ReaderAiPrefetchPlannerTests {
    @Test("Double-page mode prefetches complete next spread with cover offset and bounds")
    func doubleSpreadPrefetch() {
        // Cover page 0 (coverOffset: true) -> next spread is [1, 2]
        let coverNext = ReaderAiPrefetchPlanner.prefetchIndexes(
            visible: [0],
            pageIndex: 0,
            viewMode: .page,
            spread: .double,
            totalPages: 6,
            coverOffset: true
        )
        #expect(coverNext == [1, 2])

        // Spread [1, 2] -> next spread is [3, 4]
        let midNext = ReaderAiPrefetchPlanner.prefetchIndexes(
            visible: [1, 2],
            pageIndex: 1,
            viewMode: .page,
            spread: .double,
            totalPages: 6,
            coverOffset: true
        )
        #expect(midNext == [3, 4])

        // Spread [3, 4] -> final odd page [5]
        let tailNext = ReaderAiPrefetchPlanner.prefetchIndexes(
            visible: [3, 4],
            pageIndex: 3,
            viewMode: .page,
            spread: .double,
            totalPages: 6,
            coverOffset: true
        )
        #expect(tailNext == [5])

        // Last page -> empty
        let endNext = ReaderAiPrefetchPlanner.prefetchIndexes(
            visible: [5],
            pageIndex: 5,
            viewMode: .page,
            spread: .double,
            totalPages: 6,
            coverOffset: true
        )
        #expect(endNext.isEmpty)
    }

    @Test("Single-page mode prefetches next 1 page")
    func singlePagePrefetch() {
        let next = ReaderAiPrefetchPlanner.prefetchIndexes(
            visible: [2],
            pageIndex: 2,
            viewMode: .page,
            spread: .single,
            totalPages: 5,
            coverOffset: false
        )
        #expect(next == [3])
    }

    @Test("Cancel avoidance preserves matching in-flight prefetch")
    func cancelAvoidance() {
        let sig = "book.cbz|realcugan-coreml|2|1|false"
        // Turning onto [3, 4] while [3, 4] is already enhancing -> do NOT cancel
        #expect(!ReaderAiPrefetchPlanner.shouldCancelInFlight(
            uncachedVisible: [3, 4],
            inFlightPages: [3, 4],
            currentSignature: sig,
            inFlightSignature: sig
        ))

        // Turning onto [5, 6] while [3, 4] is enhancing -> cancel stale work
        #expect(ReaderAiPrefetchPlanner.shouldCancelInFlight(
            uncachedVisible: [5, 6],
            inFlightPages: [3, 4],
            currentSignature: sig,
            inFlightSignature: sig
        ))

        // Settings changed -> cancel
        #expect(ReaderAiPrefetchPlanner.shouldCancelInFlight(
            uncachedVisible: [3, 4],
            inFlightPages: [3, 4],
            currentSignature: "book.cbz|realesrgan-coreml|4|0|false",
            inFlightSignature: sig
        ))
    }

    @Test("Directional preload predicts backward spread and detects rapid page flips")
    func directionalPreloadAndRapidFlip() {
        let backDouble = ReaderAiPrefetchPlanner.directionalPreloadIndexes(
            visible: [3, 4],
            pageIndex: 3,
            direction: -1,
            viewMode: .page,
            spread: .double,
            totalPages: 6,
            coverOffset: true
        )
        #expect(backDouble == [1, 2])

        let backAtStart = ReaderAiPrefetchPlanner.directionalPreloadIndexes(
            visible: [0],
            pageIndex: 0,
            direction: -1,
            viewMode: .page,
            spread: .single,
            totalPages: 6,
            coverOffset: false
        )
        #expect(backAtStart.isEmpty)

        let now = Date()
        #expect(ReaderAiPrefetchPlanner.isRapidFlip(since: nil, now: now) == false)
        #expect(ReaderAiPrefetchPlanner.isRapidFlip(since: now.addingTimeInterval(-0.15), now: now) == true)
        #expect(ReaderAiPrefetchPlanner.isRapidFlip(since: now.addingTimeInterval(-0.5), now: now) == false)
    }
}
