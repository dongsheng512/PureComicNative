import AppKit
import QuartzCore
import SwiftUI

@MainActor
public enum ReaderKeyboardGuard {
    public static func isTextInputResponder(_ responder: NSResponder?) -> Bool {
        responder is NSTextView || responder is NSTextField || responder is NSText
    }

    public static func isTextInputActive(in window: NSWindow? = NSApp.keyWindow) -> Bool {
        isTextInputResponder(window?.firstResponder)
    }
}

public enum ReaderCanvasMath {
    public static func targetDecodeMaxPixel(
        viewportMaxPixel: CGFloat,
        zoomScale: CGFloat,
        isEnhanced: Bool,
        isDoubleSpread: Bool = false
    ) -> CGFloat {
        if isDoubleSpread && zoomScale <= 1.05 {
            let floorPx: CGFloat = isEnhanced ? 1800 : 1400
            let desired = viewportMaxPixel * 0.78
            return min(6144, max(floorPx, desired))
        }
        let floorPx: CGFloat = isEnhanced ? 2400 : 1800
        let desired = viewportMaxPixel * max(1.0, zoomScale) * 1.15
        return min(6144, max(floorPx, desired))
    }

    public static func clampedPanOffset(
        _ offset: CGPoint,
        contentSize: CGSize,
        viewportSize: CGSize
    ) -> CGPoint {
        let maxX = max(0, (contentSize.width - viewportSize.width) / 2)
        let maxY = max(0, (contentSize.height - viewportSize.height) / 2)
        return CGPoint(
            x: min(maxX, max(-maxX, offset.x)),
            y: min(maxY, max(-maxY, offset.y))
        )
    }

    public static func doubleClickZoomPan(
        clickPoint: CGPoint,
        viewportSize: CGSize,
        baseContentSize: CGSize,
        targetZoom: CGFloat
    ) -> CGPoint {
        let offsetX = clickPoint.x - viewportSize.width / 2
        let offsetY = clickPoint.y - viewportSize.height / 2
        let raw = CGPoint(
            x: -offsetX * (targetZoom - 1) * 0.75,
            y: -offsetY * (targetZoom - 1) * 0.75
        )
        let zoomedSize = CGSize(
            width: baseContentSize.width * targetZoom,
            height: baseContentSize.height * targetZoom
        )
        return clampedPanOffset(raw, contentSize: zoomedSize, viewportSize: viewportSize)
    }

    public static func pinchZoomPan(
        cursorPoint: CGPoint,
        viewportSize: CGSize,
        currentPan: CGPoint,
        oldZoom: CGFloat,
        newZoom: CGFloat,
        baseContentSize: CGSize
    ) -> CGPoint {
        guard oldZoom > 0.0001 else { return .zero }
        if newZoom <= 1.01 { return .zero }
        let cursorFromCenter = CGPoint(
            x: cursorPoint.x - viewportSize.width / 2,
            y: cursorPoint.y - viewportSize.height / 2
        )
        let ratio = newZoom / oldZoom
        let raw = CGPoint(
            x: cursorFromCenter.x - (cursorFromCenter.x - currentPan.x) * ratio,
            y: cursorFromCenter.y - (cursorFromCenter.y - currentPan.y) * ratio
        )
        let zoomedSize = CGSize(
            width: baseContentSize.width * newZoom,
            height: baseContentSize.height * newZoom
        )
        return clampedPanOffset(raw, contentSize: zoomedSize, viewportSize: viewportSize)
    }

    /// Convert a normalized top-left-origin crop rect into `CALayer.contentsRect` coordinates.
    public static func layerContentsRect(
        fromTopLeftCrop rect: CGRect,
        contentsAreFlipped: Bool
    ) -> CGRect {
        let clamped = MarginCropAnalyzer.clampedNormalizedRect(rect)
        if MarginCropAnalyzer.isFullRect(clamped) {
            return MarginCropAnalyzer.fullRect
        }
        let y = contentsAreFlipped ? clamped.origin.y : (1.0 - clamped.origin.y - clamped.size.height)
        return CGRect(x: clamped.origin.x, y: y, width: clamped.size.width, height: clamped.size.height)
    }
}

public struct ReaderCanvasView: NSViewRepresentable {
    public let images: [NSImage]
    public let cropRects: [CGRect]
    public let direction: ReadDirection
    public let bgColor: NSColor
    public let displayStyle: ReaderDisplayStyle
    public let isDarkCanvas: Bool
    public let isFullScreen: Bool
    public let zoomScale: CGFloat
    public let onTurnVisual: (_ left: Bool) -> Void
    public let onToggleChrome: () -> Void
    public let onZoomChange: (_ scale: CGFloat) -> Void
    public let onViewportChange: (_ maxPixelSize: CGFloat) -> Void
    public let onCompareOriginalChange: (_ comparing: Bool) -> Void
    public let onWindowAvailable: (_ window: NSWindow?) -> Void

    public init(
        images: [NSImage],
        cropRects: [CGRect] = [],
        direction: ReadDirection,
        bgColor: NSColor,
        displayStyle: ReaderDisplayStyle = .native,
        isDarkCanvas: Bool = true,
        isFullScreen: Bool = false,
        zoomScale: CGFloat,
        onTurnVisual: @escaping (_ left: Bool) -> Void,
        onToggleChrome: @escaping () -> Void,
        onZoomChange: @escaping (_ scale: CGFloat) -> Void,
        onViewportChange: @escaping (_ maxPixelSize: CGFloat) -> Void,
        onCompareOriginalChange: @escaping (_ comparing: Bool) -> Void = { _ in },
        onWindowAvailable: @escaping (_ window: NSWindow?) -> Void
    ) {
        self.images = images
        self.cropRects = cropRects
        self.direction = direction
        self.bgColor = bgColor
        self.displayStyle = displayStyle
        self.isDarkCanvas = isDarkCanvas
        self.isFullScreen = isFullScreen
        self.zoomScale = zoomScale
        self.onTurnVisual = onTurnVisual
        self.onToggleChrome = onToggleChrome
        self.onZoomChange = onZoomChange
        self.onViewportChange = onViewportChange
        self.onCompareOriginalChange = onCompareOriginalChange
        self.onWindowAvailable = onWindowAvailable
    }

    public func makeNSView(context: Context) -> ReaderCanvasNSView {
        let view = ReaderCanvasNSView()
        sync(view)
        return view
    }

    public func updateNSView(_ nsView: ReaderCanvasNSView, context: Context) {
        sync(nsView)
    }

    public static func dismantleNSView(_ nsView: ReaderCanvasNSView, coordinator: ()) {
        nsView.clearCachedLayers()
        nsView.window?.backgroundColor = .windowBackgroundColor
    }

    private func sync(_ view: ReaderCanvasNSView) {
        let prevZoom = view.zoomScale
        let nextImageIds = images.map { img -> ObjectIdentifier in
            if let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                return ObjectIdentifier(cg)
            }
            return ObjectIdentifier(img)
        }
        let needsLayout = view.needsLayoutUpdate(
            imageIds: nextImageIds,
            cropRects: cropRects,
            direction: direction,
            bgColor: bgColor,
            displayStyle: displayStyle,
            isDarkCanvas: isDarkCanvas,
            isFullScreen: isFullScreen,
            zoomScale: zoomScale
        )
        view.images = images
        view.cropRects = cropRects
        view.direction = direction
        view.bgColor = bgColor
        view.displayStyle = displayStyle
        view.isDarkCanvas = isDarkCanvas
        view.isFullScreen = isFullScreen
        view.zoomScale = zoomScale
        view.onTurnVisual = onTurnVisual
        view.onToggleChrome = onToggleChrome
        view.onZoomChange = onZoomChange
        view.onViewportChange = onViewportChange
        view.onCompareOriginalChange = onCompareOriginalChange
        view.onWindowAvailable = onWindowAvailable
        if let window = view.window, window.backgroundColor != bgColor {
            window.backgroundColor = bgColor
        }
        if abs(prevZoom - zoomScale) > 0.01 {
            view.window?.invalidateCursorRects(for: view)
        }
        if needsLayout {
            view.layoutCanvasLayers()
        }
    }
}

@MainActor
public final class ReaderCanvasNSView: NSView {
    public var images: [NSImage] = []
    public var cropRects: [CGRect] = []
    public var direction: ReadDirection = .ltr
    public var bgColor: NSColor = .black
    public var displayStyle: ReaderDisplayStyle = .native
    public var isDarkCanvas: Bool = true
    public var isFullScreen: Bool = false
    public var zoomScale: CGFloat = 1.0 {
        didSet {
            if zoomScale <= 1.01 {
                panOffset = .zero
                pendingZoomAnchor = nil
            }
        }
    }

    public var onTurnVisual: ((_ left: Bool) -> Void)?
    public var onToggleChrome: (() -> Void)?
    public var onZoomChange: ((_ scale: CGFloat) -> Void)?
    public var onViewportChange: ((_ maxPixelSize: CGFloat) -> Void)?
    public var onCompareOriginalChange: ((_ comparing: Bool) -> Void)?
    public var onWindowAvailable: ((_ window: NSWindow?) -> Void)?

    private var swipeState = TrackpadSwipeState()
    private var panOffset: CGPoint = .zero
    private var pendingZoomAnchor: (point: CGPoint, targetZoom: CGFloat)?
    private var isDraggingPan = false
    private var lastReportedMaxPx: CGFloat = 0
    private var lastBaseSpreadSize: CGSize = .zero
    private var lastDrawnSpreadSize: CGSize = .zero
    private var lastSyncedImageIds: [ObjectIdentifier] = []
    private var lastSyncedCropRects: [CGRect] = []

    internal var currentPanOffsetForTesting: CGPoint { panOffset }

    internal func needsLayoutUpdate(
        imageIds: [ObjectIdentifier],
        cropRects: [CGRect],
        direction: ReadDirection,
        bgColor: NSColor,
        displayStyle: ReaderDisplayStyle,
        isDarkCanvas: Bool,
        isFullScreen: Bool,
        zoomScale: CGFloat
    ) -> Bool {
        if lastSyncedImageIds != imageIds { return true }
        if lastSyncedCropRects != cropRects { return true }
        if self.direction != direction { return true }
        if self.displayStyle != displayStyle { return true }
        if self.isDarkCanvas != isDarkCanvas { return true }
        if self.isFullScreen != isFullScreen { return true }
        if abs(self.zoomScale - zoomScale) > 0.0001 { return true }
        if self.bgColor != bgColor { return true }
        return false
    }

    internal func applyDoubleClickZoomAnchor(point: CGPoint, targetZoom: CGFloat) {
        pendingZoomAnchor = (point: point, targetZoom: targetZoom)
        onZoomChange?(targetZoom)
    }

    private let shadowLayer = CALayer()
    private let spreadClipLayer = CALayer()
    private let pageLayers: [CALayer] = [CALayer(), CALayer()]
    private let spineGradientLayer = CAGradientLayer()
    private let spineLineLayer = CALayer()
    private let borderLayer = CALayer()
    private var lastAssignedCGImageIds: [ObjectIdentifier?] = [nil, nil]

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLayers()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupLayers()
    }

    private func setupLayers() {
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize

        let root = layer ?? CALayer()
        if layer == nil {
            layer = root
        }

        shadowLayer.backgroundColor = NSColor.white.cgColor
        root.addSublayer(shadowLayer)

        spreadClipLayer.masksToBounds = true
        root.addSublayer(spreadClipLayer)

        for pLayer in pageLayers {
            pLayer.contentsGravity = .resize
            pLayer.minificationFilter = .trilinear
            pLayer.magnificationFilter = .linear
            pLayer.isHidden = true
            spreadClipLayer.addSublayer(pLayer)
        }

        spineGradientLayer.startPoint = CGPoint(x: 0, y: 0.5)
        spineGradientLayer.endPoint = CGPoint(x: 1, y: 0.5)
        spineGradientLayer.colors = [
            NSColor.clear.cgColor,
            NSColor.black.withAlphaComponent(0.10).cgColor,
            NSColor.clear.cgColor
        ]
        spineGradientLayer.isHidden = true
        spreadClipLayer.addSublayer(spineGradientLayer)

        spineLineLayer.backgroundColor = NSColor.black.withAlphaComponent(0.13).cgColor
        spineLineLayer.isHidden = true
        spreadClipLayer.addSublayer(spineLineLayer)

        borderLayer.borderWidth = 0.5
        borderLayer.borderColor = NSColor.black.withAlphaComponent(0.08).cgColor
        borderLayer.isHidden = true
        spreadClipLayer.addSublayer(borderLayer)
    }

    public override var acceptsFirstResponder: Bool { true }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowAvailable?(window)
        if let window, window.backgroundColor != bgColor {
            window.backgroundColor = bgColor
        }
        reportViewportIfNeeded()
        layoutCanvasLayers()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        reportViewportIfNeeded()
        layoutCanvasLayers()
    }

    public override func resetCursorRects() {
        super.resetCursorRects()
        if zoomScale > 1.01 {
            addCursorRect(bounds, cursor: isDraggingPan ? .closedHand : .openHand)
        }
    }

    private func reportViewportIfNeeded() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let maxPx = max(bounds.width, bounds.height) * scale
        guard maxPx > 0, abs(maxPx - lastReportedMaxPx) > 80 else { return }
        lastReportedMaxPx = maxPx
        onViewportChange?(maxPx)
    }

    private func clampedPan(_ offset: CGPoint) -> CGPoint {
        guard lastDrawnSpreadSize.width > 0, lastDrawnSpreadSize.height > 0 else {
            return offset
        }
        return ReaderCanvasMath.clampedPanOffset(
            offset,
            contentSize: lastDrawnSpreadSize,
            viewportSize: bounds.size
        )
    }

    public func clearCachedLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        images.removeAll()
        cropRects.removeAll()
        lastSyncedImageIds.removeAll()
        lastSyncedCropRects.removeAll()
        shadowLayer.shadowPath = nil
        shadowLayer.isHidden = true
        spreadClipLayer.isHidden = true
        for i in 0..<pageLayers.count {
            pageLayers[i].isHidden = true
            pageLayers[i].contents = nil
            pageLayers[i].contentsRect = MarginCropAnalyzer.fullRect
            lastAssignedCGImageIds[i] = nil
        }
    }

    public func layoutCanvasLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        layer?.backgroundColor = bgColor.cgColor
        layer?.contentsScale = scale
        lastSyncedImageIds = images.map { img in
            if let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                return ObjectIdentifier(cg)
            }
            return ObjectIdentifier(img)
        }
        lastSyncedCropRects = cropRects

        guard !images.isEmpty, bounds.width > 0, bounds.height > 0 else {
            shadowLayer.isHidden = true
            spreadClipLayer.isHidden = true
            for i in 0..<pageLayers.count {
                pageLayers[i].isHidden = true
                pageLayers[i].contents = nil
                pageLayers[i].contentsRect = MarginCropAnalyzer.fullRect
                lastAssignedCGImageIds[i] = nil
            }
            return
        }

        let rawPairs: [(image: NSImage, crop: CGRect)] = Array(images.prefix(2)).enumerated().map { idx, img in
            let rawRect = idx < cropRects.count ? cropRects[idx] : MarginCropAnalyzer.fullRect
            return (img, MarginCropAnalyzer.clampedNormalizedRect(rawRect))
        }
        let orderedPairs: [(image: NSImage, crop: CGRect)]
        if rawPairs.count >= 2 && direction == .rtl {
            orderedPairs = [rawPairs[1], rawPairs[0]]
        } else {
            orderedPairs = rawPairs
        }

        let inset: CGFloat
        switch displayStyle {
        case .native:
            inset = 0
        case .book:
            inset = (zoomScale > 1.02 || isFullScreen) ? 0 : 14
        case .gallery:
            inset = (zoomScale > 1.02 || isFullScreen) ? 0 : 20
        }
        let cornerRadius: CGFloat = (displayStyle == .gallery && zoomScale <= 1.02 && !isFullScreen) ? 6 : 0
        let availableW = max(1, bounds.width - inset * 2)
        let availableH = max(1, bounds.height - inset * 2)

        // Equal-height normalization using cropped aspect ratios so double spreads meet seamlessly at zero gap.
        let refH: CGFloat = 1000
        let normalizedWidths = orderedPairs.map { pair -> CGFloat in
            let w = max(1, pair.image.size.width * pair.crop.size.width)
            let h = max(1, pair.image.size.height * pair.crop.size.height)
            return (w / h) * refH
        }
        let totalNormW = normalizedWidths.reduce(0, +)
        guard totalNormW > 0 else { return }

        let baseFitScale = min(availableW / totalNormW, availableH / refH)
        lastBaseSpreadSize = CGSize(width: totalNormW * baseFitScale, height: refH * baseFitScale)

        let fitScale = baseFitScale * zoomScale
        let drawnTotalW = totalNormW * fitScale
        let drawnH = refH * fitScale
        lastDrawnSpreadSize = CGSize(width: drawnTotalW, height: drawnH)

        if let anchor = pendingZoomAnchor {
            pendingZoomAnchor = nil
            if zoomScale > 1.01 && abs(zoomScale - anchor.targetZoom) < 0.05 {
                panOffset = ReaderCanvasMath.doubleClickZoomPan(
                    clickPoint: anchor.point,
                    viewportSize: bounds.size,
                    baseContentSize: lastBaseSpreadSize,
                    targetZoom: zoomScale
                )
            }
        }
        panOffset = (zoomScale > 1.01) ? clampedPan(panOffset) : .zero
        let effectivePan = panOffset
        let rawSpreadRect = NSRect(
            x: (bounds.width - drawnTotalW) / 2 + effectivePan.x,
            y: (bounds.height - drawnH) / 2 + effectivePan.y,
            width: drawnTotalW,
            height: drawnH
        )
        let spreadRect = backingAlignedRect(rawSpreadRect, options: .alignAllEdgesNearest)

        if displayStyle != .native {
            shadowLayer.isHidden = false
            shadowLayer.frame = spreadRect
            shadowLayer.cornerRadius = cornerRadius
            shadowLayer.shadowColor = NSColor.black.cgColor
            if displayStyle == .gallery {
                shadowLayer.shadowOpacity = isDarkCanvas ? 0.50 : 0.16
                shadowLayer.shadowRadius = isDarkCanvas ? 22 : 20
                shadowLayer.shadowOffset = NSSize(width: 0, height: isDarkCanvas ? -5 : -4)
            } else {
                shadowLayer.shadowOpacity = isDarkCanvas ? 0.45 : 0.14
                shadowLayer.shadowRadius = isDarkCanvas ? 18 : 14
                shadowLayer.shadowOffset = NSSize(width: 0, height: isDarkCanvas ? -4 : -3)
            }
            let localRect = CGRect(origin: .zero, size: spreadRect.size)
            shadowLayer.shadowPath = cornerRadius > 0
                ? CGPath(roundedRect: localRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
                : CGPath(rect: localRect, transform: nil)
        } else {
            shadowLayer.isHidden = true
        }

        spreadClipLayer.isHidden = false
        spreadClipLayer.frame = spreadRect
        spreadClipLayer.cornerRadius = cornerRadius
        spreadClipLayer.contentsScale = scale

        var cursorX: CGFloat = 0
        for idx in 0..<pageLayers.count {
            let pLayer = pageLayers[idx]
            if idx < orderedPairs.count {
                let img = orderedPairs[idx].image
                let crop = orderedPairs[idx].crop
                let pageWidth = (idx == orderedPairs.count - 1)
                    ? (spreadRect.width - cursorX)
                    : (normalizedWidths[idx] * fitScale)
                let rawLocalRect = NSRect(
                    x: spreadRect.minX + cursorX,
                    y: spreadRect.minY,
                    width: pageWidth,
                    height: spreadRect.height
                )
                let aligned = backingAlignedRect(rawLocalRect, options: .alignAllEdgesNearest)
                let localFrame = NSRect(
                    x: aligned.minX - spreadRect.minX,
                    y: 0,
                    width: aligned.width,
                    height: spreadRect.height
                )
                pLayer.isHidden = false
                pLayer.frame = localFrame
                pLayer.contentsScale = scale
                pLayer.contentsRect = ReaderCanvasMath.layerContentsRect(
                    fromTopLeftCrop: crop,
                    contentsAreFlipped: pLayer.contentsAreFlipped()
                )
                if let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    let objId = ObjectIdentifier(cg)
                    if lastAssignedCGImageIds[idx] != objId {
                        pLayer.contents = cg
                        lastAssignedCGImageIds[idx] = objId
                    }
                } else if lastAssignedCGImageIds[idx] != ObjectIdentifier(img) {
                    pLayer.contents = img
                    lastAssignedCGImageIds[idx] = ObjectIdentifier(img)
                }
                cursorX += aligned.width
            } else {
                pLayer.isHidden = true
                pLayer.contents = nil
                pLayer.contentsRect = MarginCropAnalyzer.fullRect
                lastAssignedCGImageIds[idx] = nil
            }
        }

        if displayStyle == .book && orderedPairs.count == 2 {
            let seamX = normalizedWidths[0] * fitScale
            let creaseW = min(22, spreadRect.height * 0.028)
            spineGradientLayer.isHidden = false
            spineGradientLayer.frame = CGRect(x: seamX - creaseW / 2, y: 0, width: creaseW, height: spreadRect.height)
            spineLineLayer.isHidden = false
            spineLineLayer.frame = CGRect(x: seamX - 0.25, y: 0, width: 0.5, height: spreadRect.height)
        } else {
            spineGradientLayer.isHidden = true
            spineLineLayer.isHidden = true
        }

        if displayStyle != .native && !isDarkCanvas {
            borderLayer.isHidden = false
            borderLayer.frame = CGRect(origin: .zero, size: spreadRect.size)
            borderLayer.cornerRadius = cornerRadius
        } else {
            borderLayer.isHidden = true
        }
    }

    public override func scrollWheel(with event: NSEvent) {
        if zoomScale > 1.01 {
            panOffset = clampedPan(CGPoint(
                x: panOffset.x + event.scrollingDeltaX,
                y: panOffset.y - event.scrollingDeltaY
            ))
            layoutCanvasLayers()
            return
        }

        let phase: TrackpadSwipeState.GesturePhase
        switch event.phase {
        case .began: phase = .began
        case .changed: phase = .changed
        case .ended: phase = .ended
        case .cancelled: phase = .cancelled
        default: phase = .none
        }

        let hasMomentum = event.momentumPhase != [] && event.momentumPhase != .ended && event.momentumPhase != .cancelled
        if let dir = swipeState.handleScroll(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            phase: phase,
            hasMomentum: hasMomentum,
            timestamp: event.timestamp,
            direction: direction
        ) {
            onTurnVisual?(dir == (direction == .rtl ? 1 : -1))
        }
    }

    public override func magnify(with event: NSEvent) {
        let oldZoom = zoomScale
        let next = min(3.0, max(1.0, oldZoom * (1.0 + event.magnification)))
        guard abs(next - oldZoom) > 0.0005 else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if lastBaseSpreadSize.width > 0 && lastBaseSpreadSize.height > 0 {
            let nextPan = ReaderCanvasMath.pinchZoomPan(
                cursorPoint: pt,
                viewportSize: bounds.size,
                currentPan: panOffset,
                oldZoom: oldZoom,
                newZoom: next,
                baseContentSize: lastBaseSpreadSize
            )
            panOffset = next <= 1.01 ? .zero : nextPan
        }
        zoomScale = next
        layoutCanvasLayers()
        window?.invalidateCursorRects(for: self)
        onZoomChange?(next)
    }

    public override func mouseDown(with event: NSEvent) {
        if zoomScale > 1.01 {
            isDraggingPan = true
            window?.invalidateCursorRects(for: self)
        }
    }

    public override func mouseDragged(with event: NSEvent) {
        guard zoomScale > 1.01 else { return }
        panOffset = clampedPan(CGPoint(
            x: panOffset.x + event.deltaX,
            y: panOffset.y - event.deltaY
        ))
        layoutCanvasLayers()
    }

    public override func mouseUp(with event: NSEvent) {
        if isDraggingPan {
            isDraggingPan = false
            window?.invalidateCursorRects(for: self)
        }
        if event.clickCount == 2 {
            if zoomScale > 1.05 {
                pendingZoomAnchor = nil
                panOffset = .zero
                onZoomChange?(1.0)
            } else {
                let targetZoom: CGFloat = 1.8
                let pt = convert(event.locationInWindow, from: nil)
                applyDoubleClickZoomAnchor(point: pt, targetZoom: targetZoom)
            }
            return
        }
        guard zoomScale <= 1.01, bounds.width > 0 else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let ratio = pt.x / bounds.width
        if ratio < 0.30 {
            onTurnVisual?(true)
        } else if ratio > 0.70 {
            onTurnVisual?(false)
        } else {
            onToggleChrome?()
        }
    }
}
