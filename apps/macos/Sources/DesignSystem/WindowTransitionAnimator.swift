import AppKit
import QuartzCore
import SwiftUI

public enum WindowTransitionMath {
    /// Computes a target window frame anchored to the current window's horizontal center
    /// and top edge (`midX`, `maxY`), clamped within `visibleFrame` and respecting `minSize`.
    public static func anchoredFrame(
        for targetSize: CGSize,
        from currentFrame: CGRect,
        visibleFrame: CGRect,
        minSize: CGSize = CGSize(width: 360, height: 320)
    ) -> CGRect {
        let maxW = max(1, visibleFrame.width)
        let maxH = max(1, visibleFrame.height)
        let clampedW = min(maxW, max(minSize.width, round(targetSize.width)))
        let clampedH = min(maxH, max(minSize.height, round(targetSize.height)))

        let desiredX = round(currentFrame.midX - clampedW / 2)
        let desiredY = round(currentFrame.maxY - clampedH)

        let minX = visibleFrame.minX
        let maxX = visibleFrame.minX + max(0, visibleFrame.width - clampedW)
        let minY = visibleFrame.minY
        let maxY = visibleFrame.minY + max(0, visibleFrame.height - clampedH)

        let x = min(maxX, max(minX, desiredX))
        let y = min(maxY, max(minY, desiredY))
        return CGRect(x: x, y: y, width: clampedW, height: clampedH)
    }

    public static func isSignificantlyDifferent(
        _ a: CGRect,
        _ b: CGRect,
        threshold: CGFloat = 1.5
    ) -> Bool {
        abs(a.origin.x - b.origin.x) > threshold
            || abs(a.origin.y - b.origin.y) > threshold
            || abs(a.size.width - b.size.width) > threshold
            || abs(a.size.height - b.size.height) > threshold
    }
}

public enum WindowTransitionAnimator {
    @MainActor
    public static func animate(
        _ window: NSWindow,
        to targetFrame: CGRect,
        duration: TimeInterval = 0.26,
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        if window.styleMask.contains(.fullScreen)
            || !WindowTransitionMath.isSignificantlyDifferent(window.frame, targetFrame) {
            completion?()
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.allowsImplicitAnimation = true
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            window.animator().setFrame(targetFrame, display: true)
        } completionHandler: {
            Task { @MainActor in
                completion?()
            }
        }
    }
}

public struct HostWindowObserver: NSViewRepresentable {
    private let onResolve: @MainActor (NSWindow) -> Void

    public init(onResolve: @escaping @MainActor (NSWindow) -> Void) {
        self.onResolve = onResolve
    }

    public func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onResolve = onResolve
        return view
    }

    public func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.onResolve = onResolve
        if let window = nsView.window {
            onResolve(window)
        }
    }

    public final class ObserverView: NSView {
        var onResolve: (@MainActor (NSWindow) -> Void)?

        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            let callback = onResolve
            Task { @MainActor in
                callback?(window)
            }
        }
    }
}
