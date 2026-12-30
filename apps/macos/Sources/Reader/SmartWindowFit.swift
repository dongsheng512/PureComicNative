import AppKit
import DesignSystem
import Foundation

public struct ContentSize: Sendable, Equatable {
    public let width: CGFloat
    public let height: CGFloat

    public init(width: CGFloat, height: CGFloat) {
        self.width = width
        self.height = height
    }
}

public enum SmartWindowFitMath {
    public static let minWindowSize = CGSize(width: 360, height: 320)
    public static let screenMargin: CGFloat = 24

    /// Compute combined content aspect size. Double spreads normalize both pages to equal height.
    /// When `estimateDoubleFromSingle == true`, a portrait single cover doubles its width so
    /// opening page 1 in double-page mode doesn't lock the window into a narrow single-page box.
    public static func measurePageContent(
        sizes: [ContentSize],
        spread: SpreadMode,
        estimateDoubleFromSingle: Bool = false
    ) -> ContentSize {
        guard !sizes.isEmpty else {
            return ContentSize(width: 800, height: 1200)
        }
        if spread == .double {
            if sizes.count >= 2 {
                let h0 = max(1, sizes[0].height)
                let h1 = max(1, sizes[1].height)
                let refH = max(h0, h1)
                let w0 = (max(1, sizes[0].width) / h0) * refH
                let w1 = (max(1, sizes[1].width) / h1) * refH
                return ContentSize(
                    width: max(1, round(w0 + w1)),
                    height: max(1, round(refH))
                )
            }
            if estimateDoubleFromSingle {
                let w = max(1, sizes[0].width)
                let h = max(1, sizes[0].height)
                return (w / h >= 1.15)
                    ? ContentSize(width: w, height: h)
                    : ContentSize(width: w * 2, height: h)
            }
        }
        return ContentSize(
            width: max(1, sizes[0].width),
            height: max(1, sizes[0].height)
        )
    }

    /// Compute an aspect-fitted AppKit window rect inside `visibleFrame` (bottom-left origin).
    public static func computeFittedWindowRect(
        content: ContentSize,
        chromeHeight: CGFloat,
        visibleFrame: CGRect,
        currentOrigin: CGPoint? = nil,
        center: Bool = false,
        anchorFrame: CGRect? = nil
    ) -> CGRect {
        let contentW = max(1, content.width)
        let contentH = max(1, content.height)

        let maxW = max(minWindowSize.width, visibleFrame.width - screenMargin * 2)
        let maxH = max(minWindowSize.height, visibleFrame.height - screenMargin * 2)
        let availH = max(1, maxH - chromeHeight)

        let fitScale = min(maxW / contentW, availH / contentH)
        let winW = max(minWindowSize.width, min(maxW, round(contentW * fitScale)))
        let winH = max(minWindowSize.height, min(maxH, round(contentH * fitScale) + chromeHeight))

        if !center, let anchorFrame {
            return WindowTransitionMath.anchoredFrame(
                for: CGSize(width: winW, height: winH),
                from: anchorFrame,
                visibleFrame: visibleFrame,
                minSize: minWindowSize
            )
        }

        let minX = visibleFrame.minX
        let minY = visibleFrame.minY
        let maxX = visibleFrame.minX + max(0, visibleFrame.width - winW)
        let maxY = visibleFrame.minY + max(0, visibleFrame.height - winH)

        let originX: CGFloat
        let originY: CGFloat

        if center || currentOrigin == nil {
            let cx = round(visibleFrame.minX + (visibleFrame.width - winW) / 2)
            let cy = round(visibleFrame.minY + (visibleFrame.height - winH) / 2)
            originX = min(maxX, max(minX, cx))
            originY = min(maxY, max(minY, cy))
        } else if let pos = currentOrigin {
            originX = min(maxX, max(minX, round(pos.x)))
            originY = min(maxY, max(minY, round(pos.y)))
        } else {
            originX = minX
            originY = minY
        }

        return CGRect(x: originX, y: originY, width: winW, height: winH)
    }
}

@MainActor
public final class SmartWindowController {
    private var savedFrame: CGRect?

    public init() {}

    public func saveIfNeeded(window: NSWindow?) {
        guard savedFrame == nil, let window else { return }
        if !window.styleMask.contains(.fullScreen) {
            savedFrame = window.frame
        }
    }

    public func applySmartFit(
        window: NSWindow?,
        content: ContentSize,
        center: Bool = false
    ) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        saveIfNeeded(window: window)
        let visibleFrame = (window.screen ?? NSScreen.main)?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let chromeHeight = max(0, window.frame.height - window.contentLayoutRect.height)
        let target = SmartWindowFitMath.computeFittedWindowRect(
            content: content,
            chromeHeight: chromeHeight,
            visibleFrame: visibleFrame,
            currentOrigin: window.frame.origin,
            center: center,
            anchorFrame: center ? nil : window.frame
        )
        WindowTransitionAnimator.animate(window, to: target)
    }

    public func takeSavedFrame() -> CGRect? {
        let frame = savedFrame
        savedFrame = nil
        return frame
    }

    public func restoreIfNeeded(window: NSWindow?) {
        guard let frame = takeSavedFrame() else { return }
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        WindowTransitionAnimator.animate(window, to: frame)
    }
}
