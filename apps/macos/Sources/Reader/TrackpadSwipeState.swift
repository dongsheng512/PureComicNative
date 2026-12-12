import Foundation

public struct TrackpadSwipeState: Sendable {
    public enum GesturePhase: Sendable, Equatable {
        case began
        case changed
        case ended
        case cancelled
        case none
    }

    public static let axisRatio: CGFloat = 1.25
    public static let minDelta: CGFloat = 2.0
    public static let threshold: CGFloat = 48.0
    public static let wheelCooldown: TimeInterval = 0.22

    private var accumulatedX: CGFloat = 0
    private var locked: Bool = false
    private var lastWheelTurnAt: TimeInterval = -10

    public init() {}

    /// Handle a scroll wheel / trackpad swipe sample.
    /// Returns `+1` for next page, `-1` for previous page, or `nil` if no turn should trigger.
    ///
    /// On macOS AppKit, swiping two fingers left produces `scrollingDeltaX < 0`
    /// (content moves left → next page in LTR, previous page in RTL).
    public mutating func handleScroll(
        deltaX: CGFloat,
        deltaY: CGFloat,
        phase: GesturePhase,
        hasMomentum: Bool,
        timestamp: TimeInterval,
        direction: ReadDirection
    ) -> Int? {
        if hasMomentum {
            return nil
        }

        switch phase {
        case .began:
            accumulatedX = 0
            locked = false
        case .ended, .cancelled:
            accumulatedX = 0
            locked = false
            return nil
        case .changed, .none:
            break
        }

        guard deltaX.isFinite, deltaY.isFinite else { return nil }
        guard abs(deltaX) >= Self.minDelta else { return nil }
        guard abs(deltaX) >= abs(deltaY) * Self.axisRatio else { return nil }

        if phase == .none {
            // Discrete mouse wheel without trackpad phases: apply simple cooldown debounce.
            guard timestamp - lastWheelTurnAt >= Self.wheelCooldown else { return nil }
            lastWheelTurnAt = timestamp
            return turnDir(deltaX: deltaX, direction: direction)
        }

        if locked {
            return nil
        }

        accumulatedX += deltaX
        if abs(accumulatedX) >= Self.threshold {
            let dir = turnDir(deltaX: accumulatedX, direction: direction)
            accumulatedX = 0
            locked = true
            return dir
        }

        return nil
    }

    private func turnDir(deltaX: CGFloat, direction: ReadDirection) -> Int {
        // AppKit: fingers swipe left => scrollingDeltaX < 0 => next page (+1) in LTR
        let ltr = deltaX < 0 ? 1 : -1
        return direction == .rtl ? -ltr : ltr
    }
}
