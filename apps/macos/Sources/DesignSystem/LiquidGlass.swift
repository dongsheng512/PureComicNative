import AppKit
import SwiftUI

public struct AdaptiveGlassContainer<Content: View>: View {
    private let spacing: CGFloat
    private let content: Content

    public init(spacing: CGFloat = 10, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    public var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
    }
}

public extension View {
    @ViewBuilder
    func adaptiveGlass<S: InsettableShape>(
        interactive: Bool = true,
        tint: Color? = nil,
        in shape: S
    ) -> some View {
        if #available(macOS 26.0, *) {
            if let tint {
                self.glassEffect(Glass.regular.tint(tint).interactive(interactive), in: shape)
            } else {
                self.glassEffect(Glass.regular.interactive(interactive), in: shape)
            }
        } else {
            self
                .background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
                )
        }
    }

    func adaptiveGlassCapsule(interactive: Bool = true, tint: Color? = nil) -> some View {
        adaptiveGlass(interactive: interactive, tint: tint, in: Capsule())
    }

    func adaptiveGlassCircle(interactive: Bool = true, tint: Color? = nil) -> some View {
        adaptiveGlass(interactive: interactive, tint: tint, in: Circle())
    }

    @ViewBuilder
    func adaptiveGlassFallbackShadow(
        color: Color = .black.opacity(0.12),
        radius: CGFloat = 8,
        y: CGFloat = 2
    ) -> some View {
        if #available(macOS 26.0, *) {
            self
        } else {
            self.shadow(color: color, radius: radius, y: y)
        }
    }

    @ViewBuilder
    func adaptiveTopScrollEdgeEffect() -> some View {
        if #available(macOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }

    func hoverHighlight(cornerRadius: CGFloat = 6) -> some View {
        modifier(HoverHighlightModifier(cornerRadius: cornerRadius, isCapsule: false))
    }

    func hoverCapsuleHighlight() -> some View {
        modifier(HoverHighlightModifier(cornerRadius: 0, isCapsule: true))
    }

    func coverOverlayCircle(size: CGFloat, style: CoverOverlayButtonStyle = .frosted) -> some View {
        modifier(CoverOverlayCircleModifier(size: size, style: style))
    }
}

public enum CoverOverlayButtonStyle: Sendable {
    case frosted
    case accent
}

private struct HoverHighlightModifier: ViewModifier {
    let cornerRadius: CGFloat
    let isCapsule: Bool
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .background {
                if isCapsule {
                    Capsule()
                        .fill(Color.primary.opacity(isHovered ? 0.10 : 0))
                } else {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color.primary.opacity(isHovered ? 0.09 : 0))
                }
            }
            .animation(.easeOut(duration: 0.12), value: isHovered)
            .onHover { isHovered = $0 }
    }
}

private struct CoverOverlayCircleModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let size: CGFloat
    let style: CoverOverlayButtonStyle
    @State private var isHovered = false

    func body(content: Content) -> some View {
        switch style {
        case .frosted:
            let tintOpacity: Double = colorScheme == .dark
                ? (isHovered ? 0.34 : 0.22)
                : (isHovered ? 0.56 : 0.42)
            let tintColor: Color = colorScheme == .dark ? .black : .white
            let strokeColor: Color = colorScheme == .dark
                ? Color.white.opacity(isHovered ? 0.34 : 0.22)
                : Color.white.opacity(isHovered ? 0.92 : 0.78)
            content
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
                .background(.regularMaterial, in: Circle())
                .background(tintColor.opacity(tintOpacity), in: Circle())
                .overlay(
                    Circle()
                        .strokeBorder(strokeColor, lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.32 : 0.16), radius: 5, y: 2)
                .scaleEffect(isHovered ? 1.05 : 1.0)
                .contentShape(Circle())
                .animation(.easeOut(duration: 0.12), value: isHovered)
                .onHover { isHovered = $0 }
        case .accent:
            content
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Color.accentColor.opacity(isHovered ? 1.0 : 0.92), in: Circle())
                .overlay(
                    Circle()
                        .strokeBorder(Color.white.opacity(0.32), lineWidth: 0.75)
                )
                .shadow(color: Color.accentColor.opacity(0.34), radius: 6, y: 2)
                .scaleEffect(isHovered ? 1.06 : 1.0)
                .contentShape(Circle())
                .animation(.easeOut(duration: 0.12), value: isHovered)
                .onHover { isHovered = $0 }
        }
    }
}

public struct WindowChromeConfigurator: NSViewRepresentable {
    public let hideTrafficLights: Bool
    public let barHeight: CGFloat
    public let onFullScreenChange: ((Bool) -> Void)?

    public static var trafficLightSpacerWidth: CGFloat {
        if #available(macOS 26.0, *) {
            return 68
        } else {
            return 58
        }
    }

    public init(
        hideTrafficLights: Bool = false,
        barHeight: CGFloat = 52,
        onFullScreenChange: ((Bool) -> Void)? = nil
    ) {
        self.hideTrafficLights = hideTrafficLights
        self.barHeight = barHeight
        self.onFullScreenChange = onFullScreenChange
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        coordinator.barHeight = barHeight
        coordinator.hideTrafficLights = hideTrafficLights
        coordinator.onFullScreenChange = onFullScreenChange
        DispatchQueue.main.async { [weak view, weak coordinator] in
            if let window = view?.window {
                coordinator?.attach(to: window)
            }
        }
        return view
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        let coordinator = context.coordinator
        let hiddenChanged = coordinator.hideTrafficLights != hideTrafficLights
        let barHeightChanged = coordinator.barHeight != barHeight
        let windowChanged = nsView.window != nil && coordinator.window !== nsView.window
        let needsAttach = coordinator.window == nil

        coordinator.barHeight = barHeight
        coordinator.hideTrafficLights = hideTrafficLights
        coordinator.onFullScreenChange = onFullScreenChange

        guard hiddenChanged || barHeightChanged || windowChanged || needsAttach else {
            return
        }

        DispatchQueue.main.async { [weak nsView, weak coordinator] in
            guard let coordinator, let window = nsView?.window else { return }
            if coordinator.window !== window {
                coordinator.attach(to: window)
            } else {
                if coordinator.lastAppliedBarHeight != coordinator.barHeight {
                    coordinator.applyTrafficLightLayout()
                }
                if coordinator.lastAppliedHideTrafficLights != coordinator.hideTrafficLights {
                    coordinator.applyTrafficLightVisibility(animated: true)
                }
            }
        }
    }

    public static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    public final class Coordinator {
        weak var window: NSWindow?
        var barHeight: CGFloat = 52
        var hideTrafficLights: Bool = false
        var lastAppliedBarHeight: CGFloat?
        var lastAppliedHideTrafficLights: Bool?
        var onFullScreenChange: ((Bool) -> Void)?
        private var isApplyingLayout = false
        private var nativeButtonPitch: CGFloat?
        nonisolated(unsafe) var notificationTokens: [NSObjectProtocol] = []
        nonisolated(unsafe) var buttonFrameObservation: NSKeyValueObservation?
        nonisolated(unsafe) var titlebarContainerObservation: NSKeyValueObservation?
        nonisolated(unsafe) var titlebarViewObservation: NSKeyValueObservation?
        nonisolated(unsafe) var appearanceObservation: NSKeyValueObservation?

        deinit {
            for token in notificationTokens {
                NotificationCenter.default.removeObserver(token)
            }
            buttonFrameObservation?.invalidate()
            titlebarContainerObservation?.invalidate()
            titlebarViewObservation?.invalidate()
            appearanceObservation?.invalidate()
        }

        func detach() {
            for token in notificationTokens {
                NotificationCenter.default.removeObserver(token)
            }
            notificationTokens.removeAll()
            buttonFrameObservation?.invalidate()
            buttonFrameObservation = nil
            titlebarContainerObservation?.invalidate()
            titlebarContainerObservation = nil
            titlebarViewObservation?.invalidate()
            titlebarViewObservation = nil
            appearanceObservation?.invalidate()
            appearanceObservation = nil
            nativeButtonPitch = nil
            lastAppliedBarHeight = nil
            lastAppliedHideTrafficLights = nil
            window = nil
        }

        func attach(to window: NSWindow) {
            if self.window !== window {
                detach()
                self.window = window

                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                if !window.styleMask.contains(.fullSizeContentView) {
                    window.styleMask.insert(.fullSizeContentView)
                }
                window.isMovableByWindowBackground = false

                let center = NotificationCenter.default
                let layoutNames: [NSNotification.Name] = [
                    NSWindow.didResizeNotification,
                    NSWindow.didEndLiveResizeNotification,
                    NSWindow.didBecomeKeyNotification,
                    NSWindow.didResignKeyNotification
                ]
                for name in layoutNames {
                    let token = center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated {
                            self?.applyTrafficLightLayout()
                            self?.applyTrafficLightVisibility(animated: false)
                        }
                    }
                    notificationTokens.append(token)
                }

                let willEnterToken = center.addObserver(
                    forName: NSWindow.willEnterFullScreenNotification,
                    object: window,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.onFullScreenChange?(true)
                    }
                }
                notificationTokens.append(willEnterToken)

                let didEnterToken = center.addObserver(
                    forName: NSWindow.didEnterFullScreenNotification,
                    object: window,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.onFullScreenChange?(true)
                        self?.restoreFullScreenTrafficLights()
                    }
                }
                notificationTokens.append(didEnterToken)

                let willExitToken = center.addObserver(
                    forName: NSWindow.willExitFullScreenNotification,
                    object: window,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.onFullScreenChange?(false)
                    }
                }
                notificationTokens.append(willExitToken)

                let didExitToken = center.addObserver(
                    forName: NSWindow.didExitFullScreenNotification,
                    object: window,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.onFullScreenChange?(false)
                        self?.applyTrafficLightLayout()
                        self?.applyTrafficLightVisibility(animated: false)
                    }
                }
                notificationTokens.append(didExitToken)

                if let closeButton = window.standardWindowButton(.closeButton) {
                    buttonFrameObservation = closeButton.observe(\.frame, options: [.new]) { [weak self] _, _ in
                        Task { @MainActor [weak self] in
                            self?.applyTrafficLightLayout()
                        }
                    }
                    if let titlebarView = closeButton.superview {
                        titlebarViewObservation = titlebarView.observe(\.frame, options: [.new]) { [weak self] _, _ in
                            Task { @MainActor [weak self] in
                                self?.applyTrafficLightLayout()
                            }
                        }
                        if let titlebarContainerView = titlebarView.superview {
                            titlebarContainerObservation = titlebarContainerView.observe(\.frame, options: [.new]) { [weak self] _, _ in
                                Task { @MainActor [weak self] in
                                    self?.applyTrafficLightLayout()
                                }
                            }
                        }
                    }
                }

                appearanceObservation = window.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                    Task { @MainActor [weak self] in
                        self?.applyTrafficLightLayout()
                        self?.applyTrafficLightVisibility(animated: false)
                        DispatchQueue.main.async { [weak self] in
                            self?.applyTrafficLightLayout()
                            self?.applyTrafficLightVisibility(animated: false)
                        }
                    }
                }
            }

            onFullScreenChange?(window.styleMask.contains(.fullScreen))
            applyTrafficLightLayout()
            applyTrafficLightVisibility(animated: false)
        }

        func applyTrafficLightLayout() {
            guard let window, !isApplyingLayout, !window.styleMask.contains(.fullScreen) else { return }
            guard let closeButton = window.standardWindowButton(.closeButton),
                  let miniaturizeButton = window.standardWindowButton(.miniaturizeButton),
                  let zoomButton = window.standardWindowButton(.zoomButton),
                  let titlebarView = closeButton.superview,
                  let titlebarContainerView = titlebarView.superview,
                  let themeFrame = titlebarContainerView.superview else {
                return
            }

            isApplyingLayout = true
            defer { isApplyingLayout = false }
            lastAppliedBarHeight = barHeight

            let containerY: CGFloat = themeFrame.isFlipped ? 0 : (themeFrame.bounds.height - barHeight)
            let targetContainerFrame = NSRect(
                x: 0,
                y: containerY,
                width: themeFrame.bounds.width,
                height: barHeight
            )
            if titlebarContainerView.frame != targetContainerFrame {
                titlebarContainerView.frame = targetContainerFrame
            }
            if titlebarView.frame != titlebarContainerView.bounds {
                titlebarView.frame = titlebarContainerView.bounds
            }

            let observed = miniaturizeButton.frame.minX - closeButton.frame.minX
            if nativeButtonPitch == nil && observed > 0 {
                nativeButtonPitch = observed
            }
            let spacing = nativeButtonPitch ?? max(20, closeButton.frame.width + 8)
            let leadingX: CGFloat
            if #available(macOS 26.0, *) {
                leadingX = 20
            } else {
                leadingX = 14
            }
            let buttons = [closeButton, miniaturizeButton, zoomButton]
            for (index, button) in buttons.enumerated() {
                let size = button.frame.size
                let targetOrigin = NSPoint(
                    x: leadingX + CGFloat(index) * spacing,
                    y: round((barHeight - size.height) / 2)
                )
                if button.frame.origin != targetOrigin {
                    button.setFrameOrigin(targetOrigin)
                }
            }
        }

        func applyTrafficLightVisibility(animated: Bool) {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            lastAppliedHideTrafficLights = hideTrafficLights
            let targetAlpha: CGFloat = hideTrafficLights ? 0.0 : 1.0
            let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
            if animated {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.18
                    for type in buttons {
                        window.standardWindowButton(type)?.animator().alphaValue = targetAlpha
                    }
                }
            } else {
                for type in buttons {
                    window.standardWindowButton(type)?.alphaValue = targetAlpha
                }
            }
        }

        private func restoreFullScreenTrafficLights() {
            guard let window else { return }
            for type: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(type)?.alphaValue = 1.0
            }
        }
    }
}

public struct WindowDragArea: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> DraggableNSView {
        DraggableNSView()
    }

    public func updateNSView(_ nsView: DraggableNSView, context: Context) {}

    public final class DraggableNSView: NSView {
        public override var mouseDownCanMoveWindow: Bool { true }

        public override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                window?.performZoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }
    }
}
