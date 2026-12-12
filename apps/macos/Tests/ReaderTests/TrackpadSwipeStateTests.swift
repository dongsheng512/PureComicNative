import Reader
import Testing

@Suite("TrackpadSwipeState Tests")
struct TrackpadSwipeStateTests {
    @Test("Single swipe triggers once and ignores momentum tail")
    func singleSwipeAndMomentumRejection() {
        var state = TrackpadSwipeState()

        // Swipe fingers left (scrollingDeltaX < 0) in LTR => next page (+1)
        #expect(state.handleScroll(deltaX: -10, deltaY: 0, phase: .began, hasMomentum: false, timestamp: 1.0, direction: .ltr) == nil)
        #expect(state.handleScroll(deltaX: -20, deltaY: 1, phase: .changed, hasMomentum: false, timestamp: 1.01, direction: .ltr) == nil)
        #expect(state.handleScroll(deltaX: -25, deltaY: 0, phase: .changed, hasMomentum: false, timestamp: 1.02, direction: .ltr) == 1)

        // Further events in the same gesture or momentum phase must not double-turn
        #expect(state.handleScroll(deltaX: -60, deltaY: 0, phase: .changed, hasMomentum: false, timestamp: 1.03, direction: .ltr) == nil)
        #expect(state.handleScroll(deltaX: -80, deltaY: 0, phase: .none, hasMomentum: true, timestamp: 1.05, direction: .ltr) == nil)
    }

    @Test("RTL reverses horizontal turn direction and diagonal scroll is ignored")
    func rtlAndDiagonal() {
        var state = TrackpadSwipeState()

        // Diagonal scroll (|deltaX| < 1.25 * |deltaY|) is ignored
        #expect(state.handleScroll(deltaX: -60, deltaY: 55, phase: .began, hasMomentum: false, timestamp: 2.0, direction: .rtl) == nil)

        // In RTL, swiping left (deltaX < 0) goes backward (-1)
        #expect(state.handleScroll(deltaX: -55, deltaY: 0, phase: .began, hasMomentum: false, timestamp: 2.1, direction: .rtl) == -1)

        // Discrete mouse wheel cooldown
        #expect(state.handleScroll(deltaX: 30, deltaY: 0, phase: .none, hasMomentum: false, timestamp: 3.0, direction: .ltr) == -1)
        #expect(state.handleScroll(deltaX: 30, deltaY: 0, phase: .none, hasMomentum: false, timestamp: 3.05, direction: .ltr) == nil)
    }
}
