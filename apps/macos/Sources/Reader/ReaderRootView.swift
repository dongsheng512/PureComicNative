import AppKit
import DaemonClient
import DesignSystem
import SwiftUI

private extension View {
    @ViewBuilder
    func readerAdaptiveGlassCapsule(onDark: Bool, interactive: Bool = true, accentTint: Bool = false) -> some View {
        if onDark {
            self
                .foregroundStyle(Color.white)
                .adaptiveGlassCapsule(
                    interactive: interactive,
                    tint: accentTint ? Color.accentColor.opacity(0.42) : Color.black.opacity(0.62)
                )
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
                )
                .environment(\.colorScheme, .dark)
                .adaptiveGlassFallbackShadow(color: .black.opacity(0.28), radius: 10, y: 3)
        } else {
            self
                .foregroundStyle(Color(nsColor: NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1)))
                .adaptiveGlassCapsule(
                    interactive: interactive,
                    tint: accentTint ? Color.accentColor.opacity(0.16) : Color.white.opacity(0.42)
                )
                .overlay(
                    Capsule()
                        .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.75)
                )
                .environment(\.colorScheme, .light)
                .adaptiveGlassFallbackShadow(color: .black.opacity(0.10), radius: 8, y: 2)
        }
    }

    @ViewBuilder
    func readerAdaptiveGlassCircle(onDark: Bool, interactive: Bool = true) -> some View {
        if onDark {
            self
                .foregroundStyle(Color.white)
                .adaptiveGlassCircle(interactive: interactive, tint: Color.black.opacity(0.62))
                .overlay(
                    Circle()
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
                )
                .environment(\.colorScheme, .dark)
                .adaptiveGlassFallbackShadow(color: .black.opacity(0.28), radius: 10, y: 3)
        } else {
            self
                .foregroundStyle(Color(nsColor: NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1)))
                .adaptiveGlassCircle(interactive: interactive, tint: Color.white.opacity(0.42))
                .overlay(
                    Circle()
                        .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.75)
                )
                .environment(\.colorScheme, .light)
                .adaptiveGlassFallbackShadow(color: .black.opacity(0.10), radius: 8, y: 2)
        }
    }

    func readerAdaptivePopover(onDark: Bool) -> some View {
        self
            .foregroundStyle(.primary)
            .background(PopoverWindowAppearanceView(isDark: onDark))
            .presentationBackground(
                onDark
                    ? AnyShapeStyle(Color(nsColor: NSColor(srgbRed: 0.11, green: 0.11, blue: 0.13, alpha: 0.92)))
                    : AnyShapeStyle(.regularMaterial)
            )
            .environment(\.colorScheme, onDark ? .dark : .light)
            .preferredColorScheme(onDark ? .dark : .light)
    }
}

private struct PopoverWindowAppearanceView: NSViewRepresentable {
    let isDark: Bool

    final class HostView: NSView {
        var isDark: Bool = false {
            didSet {
                if oldValue != isDark {
                    applyAppearance()
                }
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyAppearance()
        }

        func applyAppearance() {
            guard let window else { return }
            let target = NSAppearance(named: isDark ? .darkAqua : .aqua)
            if window.appearance?.name != target?.name {
                window.appearance = target
            }
        }
    }

    func makeNSView(context: Context) -> HostView {
        let view = HostView()
        view.isDark = isDark
        return view
    }

    func updateNSView(_ nsView: HostView, context: Context) {
        nsView.isDark = isDark
        nsView.applyAppearance()
    }
}

public struct ReaderRootView: View {
    @Bindable var vm: ReaderViewModel

    @State private var showSettingsPopover = false
    @State private var showAiPopover = false
    @State private var sliderValue: Double = 0
    @State private var isDraggingSlider = false
    @State private var isHoveringLeftEdge = false
    @State private var isHoveringRightEdge = false
    @State private var isFullScreen = false
    @State private var showShortcutsSheet = false
    @State private var showThumbnails = false
    @State private var isEditingPage = false
    @State private var pageJumpText = ""
    @FocusState private var pageJumpFocused: Bool
    @State private var draftEngineId: String = "realcugan-coreml"
    @State private var draftNoise: Int = 0
    @State private var confirmingClearCache = false
    @State private var clearConfirmTask: Task<Void, Never>?
    @State private var hideTimerTask: Task<Void, Never>?
    @Namespace private var modeNamespace

    public init(vm: ReaderViewModel) {
        self.vm = vm
    }

    public var body: some View {
        ZStack {
            if vm.viewMode == .webtoon {
                WebtoonStripView(vm: vm)
                    .ignoresSafeArea(.all)
            } else {
                ReaderCanvasView(
                    images: vm.canvasDisplayImages,
                    direction: vm.direction,
                    bgColor: vm.bgPreset.nsColor,
                    displayStyle: vm.displayStyle,
                    isDarkCanvas: vm.bgPreset.onDark,
                    isFullScreen: isFullScreen,
                    zoomScale: vm.zoomScale,
                    onTurnVisual: { left in
                        vm.stepVisual(left: left)
                    },
                    onToggleChrome: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            vm.toggleChrome()
                        }
                        if !vm.isChromeHidden {
                            scheduleAutoHide()
                        }
                    },
                    onZoomChange: { scale in
                        vm.setZoom(scale)
                    },
                    onViewportChange: { maxPx in
                        vm.updateViewportMaxPixel(maxPx)
                    },
                    onCompareOriginalChange: { comparing in
                        vm.showOriginalComparison = comparing
                    },
                    onWindowAvailable: { window in
                        vm.hostWindow = window
                        vm.smartWindow.saveIfNeeded(window: window)
                    }
                )
                .ignoresSafeArea(.all)

                if vm.canvasDisplayImages.isEmpty && vm.errorMessage == nil {
                    ProgressView("加载页面中...")
                        .foregroundStyle(vm.bgPreset.hudForeground)
                        .environment(\.colorScheme, vm.bgPreset.onDark ? .dark : .light)
                }
            }

            if let err = vm.errorMessage {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title2)
                    Text(err)
                        .font(.callout)
                    Button("返回书库") {
                        Task { await vm.closeReader() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(20)
                .foregroundStyle(Color.white)
                .adaptiveGlass(interactive: true, tint: Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .environment(\.colorScheme, .dark)
            }

            // Left / Right edge hover turn buttons in page mode
            if vm.viewMode == .page && vm.totalPages > 1 {
                edgeTurnOverlays
            }

            // Subtle top/bottom edge scrims on dark canvases while HUD is visible
            if !vm.isChromeHidden && vm.bgPreset.onDark {
                VStack(spacing: 0) {
                    LinearGradient(
                        colors: [Color.black.opacity(0.14), Color.clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 68)
                    Spacer()
                    LinearGradient(
                        colors: [Color.clear, Color.black.opacity(0.14)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 84)
                }
                .ignoresSafeArea(.all)
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            // Floating Smoked Liquid Glass Top Bar & Bottom Progress HUD
            VStack(spacing: 0) {
                if !vm.isChromeHidden {
                    floatingTopBar
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                Spacer()
                if !vm.isChromeHidden && vm.totalPages > 0 {
                    progressHud
                        .padding(.bottom, 20)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .ignoresSafeArea(.container, edges: .top)

            // Hold-C original comparison badge, AI busy progress pill, & edge boundary toast
            if vm.showOriginalComparison && vm.isShowingEnhanced {
                VStack {
                    Text("正在对比原图 · 松开 C 恢复增强")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .readerAdaptiveGlassCapsule(onDark: true, interactive: false)
                        .padding(.top, 60)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.move(edge: .top).combined(with: .opacity))
            } else if let toast = vm.edgeToast {
                VStack {
                    Text(toast)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .readerAdaptiveGlassCapsule(onDark: vm.bgPreset.onDark, interactive: false)
                        .padding(.top, 60)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.move(edge: .top).combined(with: .opacity))
            } else if vm.aiEnhanceOn && vm.isEnhancing && !vm.isShowingEnhanced {
                VStack {
                    HStack(spacing: 7) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("正在使用 \(vm.selectedProfile.displayName) 增强当前页…")
                            .font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .readerAdaptiveGlassCapsule(onDark: vm.bgPreset.onDark, interactive: false)
                    .padding(.top, 60)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            // Zoom reset pill (bottom-right) when zoomed in
            if vm.viewMode == .page && vm.zoomScale > 1.02 {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            vm.resetZoom()
                        } label: {
                            Text("\(Int(round(vm.zoomScale * 100)))% · ⌘0")
                                .font(.caption.monospacedDigit().weight(.medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .contentShape(Capsule())
                                .hoverCapsuleHighlight()
                        }
                        .buttonStyle(.plain)
                        .readerAdaptiveGlassCapsule(onDark: vm.bgPreset.onDark, interactive: true)
                        .help("点击或按 ⌘0 复位缩放")
                        .padding(.trailing, 18)
                        .padding(.bottom, vm.isChromeHidden ? 18 : 74)
                    }
                }
                .transition(.opacity)
            } else if vm.isChromeHidden && vm.totalPages > 0 {
                // Minimal corner page watermark in immersive mode
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(hudPageLabel)
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(vm.bgPreset.hudForeground.opacity(0.45))
                            .padding(.trailing, 18)
                            .padding(.bottom, 14)
                    }
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            if showShortcutsSheet {
                shortcutsOverlay
                    .transition(.opacity)
            }

            if showThumbnails {
                ZStack(alignment: .leading) {
                    Color.black.opacity(0.14)
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                showThumbnails = false
                            }
                        }

                    ReaderThumbnailDrawerView(
                        vm: vm,
                        onSelectPage: { idx in
                            vm.goToPage(idx)
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                showThumbnails = false
                            }
                        },
                        onClose: {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                showThumbnails = false
                            }
                        }
                    )
                    .padding(.top, 60)
                    .padding(.leading, 16)
                    .padding(.bottom, 16)
                }
                .transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .onChange(of: showThumbnails) { _, shown in
            if !shown {
                vm.clearThumbnails()
            }
        }
        .background(
            WindowChromeConfigurator(hideTrafficLights: vm.isChromeHidden, barHeight: 52) { fullScreen in
                withAnimation(.easeInOut(duration: 0.2)) {
                    isFullScreen = fullScreen
                }
            }
        )
        .onContinuousHover { phase in
            switch phase {
            case .active:
                wakeChrome()
            case .ended:
                break
            }
        }
        .onChange(of: vm.pageIndex, initial: true) { _, newVal in
            if !isDraggingSlider {
                sliderValue = Double(newVal)
            }
        }
        .onChange(of: showSettingsPopover) { _, open in
            if open { cancelAutoHide() } else { scheduleAutoHide() }
        }
        .onChange(of: showAiPopover) { _, open in
            if open { cancelAutoHide() } else { scheduleAutoHide() }
        }
        .onChange(of: showThumbnails) { _, open in
            if open { cancelAutoHide() } else { scheduleAutoHide() }
        }
        .onChange(of: isEditingPage) { _, editing in
            if editing { cancelAutoHide() } else { scheduleAutoHide() }
        }
        .onAppear {
            scheduleAutoHide()
        }
        .onDisappear {
            cancelAutoHide()
        }
        .background {
            keyboardShortcutsLayer
        }
    }

    private var floatingTopBar: some View {
        ZStack {
            WindowDragArea()
                .frame(height: 52)

            AdaptiveGlassContainer(spacing: 12) {
                ZStack {
                    // Strictly window-centered 3-way Reading Mode Pill (34pt)
                    HStack(spacing: 2) {
                        ForEach(ReadingModeChoice.allCases) { choice in
                            let isSelected = vm.readingModeChoice == choice
                            Button {
                                withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
                                    vm.setReadingMode(choice)
                                }
                                wakeChrome()
                            } label: {
                                Text(choice.label)
                                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                                    .foregroundStyle(vm.bgPreset.onDark ? Color.white.opacity(isSelected ? 1.0 : 0.78) : vm.bgPreset.hudForeground.opacity(isSelected ? 1.0 : 0.78))
                                    .padding(.horizontal, 12)
                                    .frame(height: 28)
                                    .background {
                                        if isSelected {
                                            Capsule()
                                                .fill(vm.bgPreset.onDark ? Color.white.opacity(0.20) : Color.black.opacity(0.10))
                                                .matchedGeometryEffect(id: "readerModePill", in: modeNamespace)
                                        }
                                    }
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .frame(height: 34)
                    .readerAdaptiveGlassCapsule(onDark: vm.bgPreset.onDark, interactive: true)
                    .help("单页 (1) / 双页 (2) / 竖读 (3)")

                    // Leading & Trailing Adaptive Glass Pills (34pt, aligned with traffic lights)
                    HStack(spacing: 12) {
                        if !isFullScreen {
                            Color.clear
                                .frame(width: WindowChromeConfigurator.trafficLightSpacerWidth, height: 1)
                        }

                        // Back + Book title merged capsule
                        HStack(spacing: 0) {
                            Button {
                                Task { await vm.closeReader() }
                            } label: {
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .frame(width: 30, height: 28)
                                    .contentShape(Capsule())
                                    .hoverCapsuleHighlight()
                            }
                            .buttonStyle(.plain)
                            .help("返回书库 (Esc)")

                            if !vm.bookTitle.isEmpty {
                                Rectangle()
                                    .fill(vm.bgPreset.onDark ? Color.white.opacity(0.24) : Color.black.opacity(0.14))
                                    .frame(width: 1, height: 14)
                                    .padding(.horizontal, 2)

                                Text(vm.bookTitle)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: 190, alignment: .leading)
                                    .padding(.horizontal, 8)
                            }
                        }
                        .padding(.horizontal, 4)
                        .frame(height: 34)
                        .readerAdaptiveGlassCapsule(onDark: vm.bgPreset.onDark, interactive: true)

                        Spacer()

                        // Trailing unified adaptive glass capsule: Thumbnails | Settings | AI | Full Screen
                        HStack(spacing: 2) {
                            Button {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    showThumbnails.toggle()
                                }
                                wakeChrome()
                            } label: {
                                Image(systemName: "square.grid.2x2")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(showThumbnails ? (vm.bgPreset.onDark ? Color(nsColor: .systemCyan) : Color.accentColor) : vm.bgPreset.hudForeground)
                                    .frame(width: 30, height: 28)
                                    .contentShape(Capsule())
                                    .hoverCapsuleHighlight()
                            }
                            .buttonStyle(.plain)
                            .help("页面缩略图 (G)")

                            Button {
                                showSettingsPopover.toggle()
                            } label: {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.system(size: 13.5, weight: .medium))
                                    .frame(width: 30, height: 28)
                                    .contentShape(Capsule())
                                    .hoverCapsuleHighlight()
                            }
                            .buttonStyle(.plain)
                            .help("阅读设置")
                            .popover(isPresented: $showSettingsPopover, arrowEdge: .bottom) {
                                settingsPopover
                                    .readerAdaptivePopover(onDark: vm.bgPreset.onDark)
                            }

                            HStack(spacing: 0) {
                                Button {
                                    vm.toggleAiQuick()
                                    wakeChrome()
                                } label: {
                                    Group {
                                        if vm.aiEnhanceOn && vm.isEnhancing && !vm.isShowingEnhanced {
                                            ProgressView()
                                                .controlSize(.mini)
                                        } else {
                                            Image(systemName: vm.aiEnhanceOn ? "sparkles" : "sparkle")
                                                .font(.system(size: 13.5, weight: .medium))
                                        }
                                    }
                                    .foregroundStyle(vm.aiEnhanceOn ? (vm.bgPreset.onDark ? Color(nsColor: .systemCyan) : Color.accentColor) : vm.bgPreset.hudForeground)
                                    .frame(width: 28, height: 28)
                                    .contentShape(Capsule())
                                    .hoverCapsuleHighlight()
                                }
                                .buttonStyle(.plain)
                                .help(aiPrimaryTooltip)

                                Button {
                                    draftEngineId = vm.selectedEngineId
                                    draftNoise = vm.enhanceNoise
                                    confirmingClearCache = false
                                    showAiPopover.toggle()
                                } label: {
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(vm.bgPreset.onDark ? Color.white.opacity(0.75) : vm.bgPreset.hudForeground.opacity(0.65))
                                        .frame(width: 18, height: 28)
                                        .contentShape(Capsule())
                                        .hoverCapsuleHighlight()
                                }
                                .buttonStyle(.plain)
                                .help("AI 超分参数与缓存")
                                .popover(isPresented: $showAiPopover, arrowEdge: .bottom) {
                                    aiPopover
                                        .readerAdaptivePopover(onDark: vm.bgPreset.onDark)
                                        .task {
                                            await vm.refreshEnhanceCacheStats()
                                        }
                                }
                            }

                            Button {
                                NSApp.keyWindow?.toggleFullScreen(nil)
                            } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .frame(width: 30, height: 28)
                                    .contentShape(Capsule())
                                    .hoverCapsuleHighlight()
                            }
                            .buttonStyle(.plain)
                            .help("切换全屏 (F)")
                        }
                        .padding(.horizontal, 5)
                        .frame(height: 34)
                        .readerAdaptiveGlassCapsule(onDark: vm.bgPreset.onDark, interactive: true, accentTint: vm.aiEnhanceOn)
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
        .frame(height: 52)
    }

    private var edgeTurnOverlays: some View {
        HStack {
            // Left edge hover zone
            ZStack(alignment: .leading) {
                Color.clear
                    .frame(width: 72)
                    .contentShape(Rectangle())
                if isHoveringLeftEdge {
                    AdaptiveGlassContainer(spacing: 0) {
                        Button {
                            vm.stepVisual(left: true)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 16, weight: .semibold))
                                .frame(width: 40, height: 40)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .readerAdaptiveGlassCircle(onDark: vm.bgPreset.onDark, interactive: true)
                    }
                    .padding(.leading, 16)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.15)) {
                    isHoveringLeftEdge = hovering
                }
            }

            Spacer()

            // Right edge hover zone
            ZStack(alignment: .trailing) {
                Color.clear
                    .frame(width: 72)
                    .contentShape(Rectangle())
                if isHoveringRightEdge {
                    AdaptiveGlassContainer(spacing: 0) {
                        Button {
                            vm.stepVisual(left: false)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 16, weight: .semibold))
                                .frame(width: 40, height: 40)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .readerAdaptiveGlassCircle(onDark: vm.bgPreset.onDark, interactive: true)
                    }
                    .padding(.trailing, 16)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.15)) {
                    isHoveringRightEdge = hovering
                }
            }
        }
        .padding(.vertical, 80)
    }

    private var progressHud: some View {
        VStack(spacing: 8) {
            if isDraggingSlider && vm.totalPages > 0 {
                Text("第 \(Int(round(sliderValue)) + 1) / \(vm.totalPages) 页")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .readerAdaptiveGlassCapsule(onDark: vm.bgPreset.onDark, interactive: false)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }

            AdaptiveGlassContainer(spacing: 10) {
                HStack(spacing: 12) {
                    Button {
                        if vm.viewMode == .webtoon {
                            vm.step(-1)
                        } else {
                            vm.stepVisual(left: true)
                        }
                        wakeChrome()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12.5, weight: .semibold))
                            .frame(width: 26, height: 26)
                            .contentShape(Circle())
                            .hoverCapsuleHighlight()
                    }
                    .buttonStyle(.plain)

                    if isEditingPage {
                        HStack(spacing: 4) {
                            TextField("", text: $pageJumpText)
                                .textFieldStyle(.plain)
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(vm.bgPreset.hudForeground)
                                .multilineTextAlignment(.center)
                                .frame(width: 44)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background((vm.bgPreset.onDark ? Color.white : Color.black).opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .focused($pageJumpFocused)
                                .onSubmit {
                                    if let target = ReaderNavigation.parseJumpPage(pageJumpText, totalPages: vm.totalPages) {
                                        vm.goToPage(target)
                                    }
                                    isEditingPage = false
                                    wakeChrome()
                                }
                                .onExitCommand {
                                    isEditingPage = false
                                    wakeChrome()
                                }
                            Text("/ \(vm.totalPages)")
                                .font(.caption.monospacedDigit().weight(.medium))
                                .foregroundStyle(vm.bgPreset.onDark ? Color.white.opacity(0.75) : vm.bgPreset.hudForeground.opacity(0.65))
                        }
                        .frame(minWidth: 76)
                    } else {
                        Button {
                            pageJumpText = "\(vm.pageIndex + 1)"
                            isEditingPage = true
                            pageJumpFocused = true
                            cancelAutoHide()
                        } label: {
                            Text(hudPageLabel)
                                .font(.caption.monospacedDigit().weight(.medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .frame(minWidth: 72)
                                .contentShape(Capsule())
                                .hoverCapsuleHighlight()
                        }
                        .buttonStyle(.plain)
                        .help("点击输入页码跳转")
                    }

                    Slider(
                        value: Binding(
                            get: {
                                let maxIdx = Double(max(1, vm.totalPages - 1))
                                return (vm.viewMode == .page && vm.direction == .rtl) ? (maxIdx - sliderValue) : sliderValue
                            },
                            set: { raw in
                                isDraggingSlider = true
                                cancelAutoHide()
                                let maxIdx = Double(max(1, vm.totalPages - 1))
                                sliderValue = (vm.viewMode == .page && vm.direction == .rtl) ? (maxIdx - raw) : raw
                            }
                        ),
                        in: 0...Double(max(1, vm.totalPages - 1)),
                        onEditingChanged: { editing in
                            isDraggingSlider = editing
                            if !editing {
                                vm.goToPage(Int(round(sliderValue)))
                                scheduleAutoHide()
                            }
                        }
                    )
                    .frame(width: 240)
                    .disabled(vm.totalPages <= 1)

                    Button {
                        if vm.viewMode == .webtoon {
                            vm.step(1)
                        } else {
                            vm.stepVisual(left: false)
                        }
                        wakeChrome()
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12.5, weight: .semibold))
                            .frame(width: 26, height: 26)
                            .contentShape(Circle())
                            .hoverCapsuleHighlight()
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .readerAdaptiveGlassCapsule(onDark: vm.bgPreset.onDark, interactive: true)
            }
        }
    }

    private var hudPageLabel: String {
        if vm.viewMode == .page {
            let vis = vm.visibleIndexes
            if vis.count >= 2 {
                return "\(vis[0] + 1)–\(vis[1] + 1) / \(vm.totalPages)"
            }
        }
        return "\(vm.pageIndex + 1) / \(vm.totalPages)"
    }

    private var settingsPopover: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("阅读设置")
                .font(.headline)

            if vm.viewMode == .webtoon {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("条漫栏宽")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int(round(vm.webtoonMaxWidth))) pt")
                            .font(.caption.monospacedDigit())
                    }
                    Slider(value: $vm.webtoonMaxWidth, in: 500...1400, step: 20)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("翻页方向")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("翻页方向", selection: Binding(
                        get: { vm.direction },
                        set: { vm.setDirection($0) }
                    )) {
                        ForEach(ReadDirection.allCases) { dir in
                            Text(dir.label).tag(dir)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }

                if vm.spread == .double {
                    Toggle("封面单页显示", isOn: Binding(
                        get: { vm.coverOffset },
                        set: { vm.setCoverOffset($0) }
                    ))
                }
            }

            if vm.viewMode == .page {
                VStack(alignment: .leading, spacing: 6) {
                    Text("显示方案")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("显示方案", selection: $vm.displayStyle) {
                        ForEach(ReaderDisplayStyle.allCases) { style in
                            Text(style.label).tag(style)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    Text(vm.displayStyle.summary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("画布背景")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    ForEach(ReaderBgId.allCases) { preset in
                        Button {
                            vm.bgPreset = preset
                        } label: {
                            Circle()
                                .fill(preset.swiftUIColor)
                                .frame(width: 26, height: 26)
                                .overlay(
                                    Circle()
                                        .strokeBorder(
                                            vm.bgPreset == preset ? Color.accentColor : Color.secondary.opacity(0.35),
                                            lineWidth: vm.bgPreset == preset ? 2.5 : 1
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                        .help(preset.label)
                    }
                }
            }

            if vm.viewMode == .page {
                VStack(alignment: .leading, spacing: 6) {
                    Text("窗口缩放")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        Picker("窗口适配", selection: Binding(
                            get: { vm.fitMode },
                            set: { vm.setFitMode($0) }
                        )) {
                            ForEach(FitMode.allCases) { mode in
                                Text(mode.label).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)

                        Button("贴合当前页") {
                            vm.applySmartFitNow(center: true)
                        }
                    }
                }

                HStack {
                    Text("画面缩放 \(Int(round(vm.zoomScale * 100)))%")
                        .font(.caption.monospacedDigit())
                    Spacer()
                    Button {
                        vm.setZoom(vm.zoomScale - 0.25)
                    } label: {
                        Image(systemName: "minus")
                    }
                    .controlSize(.small)

                    Button("100%") { vm.resetZoom() }
                        .controlSize(.small)

                    Button {
                        vm.setZoom(vm.zoomScale + 0.25)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .controlSize(.small)
                }
            }

            Divider()

            HStack {
                Button {
                    showSettingsPopover = false
                    showShortcutsSheet = true
                } label: {
                    Label("快捷键说明 (?)", systemImage: "keyboard")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                Spacer()
            }
        }
        .padding(16)
        .frame(width: 300)
    }

    private var aiPrimaryTooltip: String {
        if !vm.aiEnhanceOn {
            return "一键开启 AI 超分增强 (⌘⇧A)"
        }
        if vm.isEnhancing && !vm.isShowingEnhanced {
            return "正在增强当前页（点击暂停）"
        }
        return "当前页已增强 · 按住 C 对比原图（点击关闭）"
    }

    private var aiPopover: some View {
        let draftProfile = EngineCatalog.profile(id: draftEngineId, in: vm.engines)
        let engineDirty = draftEngineId != vm.selectedEngineId
        let noiseDirty = draftProfile.supportsNoise && draftNoise != vm.enhanceNoise
        let isDirty = engineDirty || noiseDirty

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(vm.aiEnhanceOn ? Color.green : Color.secondary.opacity(0.45))
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 1) {
                    Text("AI 实时超分")
                        .font(.headline)
                    Text(vm.aiEnhanceOn ? "已开启 · \(vm.selectedProfile.displayName)" : "未开启")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: $vm.aiEnhanceOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("超分引擎")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ForEach(vm.engineProfiles) { eng in
                    let selected = draftEngineId == eng.id
                    Button {
                        if eng.available {
                            draftEngineId = eng.id
                            if let clamped = eng.clampedNoise(Int8(draftNoise)) {
                                draftNoise = Int(clamped)
                            }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 13))
                                .foregroundStyle(selected ? Color.accentColor : .secondary)
                            Text(eng.displayName)
                                .font(.callout.weight(selected ? .semibold : .regular))
                            Spacer()
                            Text("\(eng.defaultScale)×")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(selected ? Color.accentColor.opacity(0.11) : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .contentShape(Rectangle())
                        .hoverHighlight(cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                    .opacity(eng.available ? 1 : 0.45)
                    .disabled(!eng.available)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("降噪等级")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !draftProfile.supportsNoise {
                        Text("该模型无独立降噪档位")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                if draftProfile.supportsNoise {
                    Picker("降噪", selection: $draftNoise) {
                        ForEach(draftProfile.noiseOptions) { opt in
                            Text(opt.shortLabel).tag(Int(opt.level))
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                } else {
                    Picker("降噪", selection: .constant(0)) {
                        Text("保守").tag(0)
                        Text("轻度").tag(1)
                        Text("标准").tag(2)
                        Text("强力").tag(3)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .disabled(true)
                    .opacity(0.42)
                }
            }

            if isDirty {
                HStack(spacing: 8) {
                    Button("放弃") {
                        draftEngineId = vm.selectedEngineId
                        draftNoise = vm.enhanceNoise
                    }
                    .controlSize(.small)
                    Spacer()
                    Button(vm.aiEnhanceOn ? "应用并重新增强" : "应用并开启增强") {
                        vm.applyAiConfig(engineId: draftEngineId, noise: draftNoise, enableIfOff: true)
                        showAiPopover = false
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.top, 2)
            }

            if vm.aiEnhanceOn {
                Toggle("临时对比原图 (或按住 C)", isOn: $vm.showOriginalComparison)
                    .font(.caption)
            }

            if let msg = vm.enhanceMessage {
                HStack(spacing: 6) {
                    if vm.isEnhancing {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if vm.isEnhancing {
                        Button("取消") {
                            Task { await vm.cancelEnhance() }
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.red)
                    }
                }
            }

            Divider()

            HStack {
                if let stats = vm.enhanceCacheStats {
                    let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(stats.bytes), countStyle: .file)
                    Text("缓存：\(stats.files) 页 · \(sizeStr)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("缓存统计加载中…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(confirmingClearCache ? "确认清空？" : "清空缓存") {
                    if confirmingClearCache {
                        clearConfirmTask?.cancel()
                        confirmingClearCache = false
                        Task { await vm.clearEnhanceCache() }
                    } else {
                        confirmingClearCache = true
                        clearConfirmTask?.cancel()
                        clearConfirmTask = Task {
                            try? await Task.sleep(for: .seconds(3))
                            if !Task.isCancelled {
                                confirmingClearCache = false
                            }
                        }
                    }
                }
                .buttonStyle(.borderless)
                .foregroundStyle(confirmingClearCache ? Color.red : Color.primary)
                .disabled((vm.enhanceCacheStats?.files ?? 0) == 0)
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    private func wakeChrome() {
        if vm.isChromeHidden {
            withAnimation(.easeOut(duration: 0.18)) {
                vm.isChromeHidden = false
            }
        }
        scheduleAutoHide()
    }

    private func cancelAutoHide() {
        hideTimerTask?.cancel()
        hideTimerTask = nil
    }

    private func scheduleAutoHide() {
        cancelAutoHide()
        guard !showSettingsPopover, !showAiPopover, !isDraggingSlider, !showThumbnails, !isEditingPage else { return }
        hideTimerTask = Task {
            try? await Task.sleep(for: .seconds(2.6))
            guard !Task.isCancelled else { return }
            guard !showSettingsPopover, !showAiPopover, !isDraggingSlider, !showThumbnails, !isEditingPage else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                vm.isChromeHidden = true
            }
        }
    }

    private var keyboardShortcutsLayer: some View {
        Group {
            Button("") { vm.stepVisual(left: true) }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("") { vm.stepVisual(left: false) }
                .keyboardShortcut(.rightArrow, modifiers: [])
            Button("") { vm.step(1) }
                .keyboardShortcut(.space, modifiers: [])
            Button("") { vm.step(-1) }
                .keyboardShortcut(.space, modifiers: .shift)
            Button("") { vm.step(-1) }
                .keyboardShortcut(.delete, modifiers: [])
            Button("") { vm.goToPage(0) }
                .keyboardShortcut(.home, modifiers: [])
            Button("") { vm.goToPage(max(0, vm.totalPages - 1)) }
                .keyboardShortcut(.end, modifiers: [])
            Button("") { vm.setReadingMode(.single) }
                .keyboardShortcut("1", modifiers: [])
            Button("") { vm.setReadingMode(.double) }
                .keyboardShortcut("2", modifiers: [])
            Button("") { vm.setReadingMode(.webtoon) }
                .keyboardShortcut("3", modifiers: [])
            Button("") { vm.setDirection(vm.direction == .ltr ? .rtl : .ltr) }
                .keyboardShortcut("r", modifiers: [])
            Button("") { NSApp.keyWindow?.toggleFullScreen(nil) }
                .keyboardShortcut("f", modifiers: [])
            Button("") {
                withAnimation(.easeInOut(duration: 0.2)) {
                    vm.toggleChrome()
                }
            }
            .keyboardShortcut("h", modifiers: [])
            Button("") {
                vm.toggleAiQuick()
            }
            .keyboardShortcut("a", modifiers: [.command, .shift])
            Button("") {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                    showThumbnails.toggle()
                }
            }
            .keyboardShortcut("g", modifiers: [])
            Button("") {
                withAnimation(.easeOut(duration: 0.16)) {
                    showShortcutsSheet.toggle()
                }
            }
            .keyboardShortcut("?", modifiers: [])
            Button("") { vm.resetZoom() }
                .keyboardShortcut("0", modifiers: [])
            Button("") { vm.resetZoom() }
                .keyboardShortcut("0", modifiers: .command)
            Button("") { vm.setZoom(vm.zoomScale + 0.25) }
                .keyboardShortcut("=", modifiers: [])
            Button("") { vm.setZoom(vm.zoomScale + 0.25) }
                .keyboardShortcut("=", modifiers: .command)
            Button("") { vm.setZoom(vm.zoomScale - 0.25) }
                .keyboardShortcut("-", modifiers: [])
            Button("") { vm.setZoom(vm.zoomScale - 0.25) }
                .keyboardShortcut("-", modifiers: .command)
            Button("") {
                if isEditingPage {
                    isEditingPage = false
                } else if showShortcutsSheet {
                    showShortcutsSheet = false
                } else if showThumbnails {
                    showThumbnails = false
                } else if vm.zoomScale > 1.02 {
                    vm.resetZoom()
                } else if NSApp.keyWindow?.styleMask.contains(.fullScreen) == true {
                    NSApp.keyWindow?.toggleFullScreen(nil)
                } else {
                    Task { await vm.closeReader() }
                }
            }
            .keyboardShortcut(.escape, modifiers: [])
        }
        .opacity(0)
        .allowsHitTesting(false)
    }

    private var shortcutsOverlay: some View {
        let rows: [(String, String)] = [
            ("← / → / Space / 滚轮", "上一页 / 下一页"),
            ("Shift+Space / Backspace", "上一页"),
            ("Home / End", "首页 / 末页"),
            ("1 / 2 / 3", "单页 / 双页 / 竖读"),
            ("G", "打开/关闭页面缩略图"),
            ("⌘⇧A", "一键开启/关闭 AI 增强"),
            ("C（按住）", "临时对比原图"),
            ("⌘+ / ⌘- / 捏合 / 双击", "缩放 / 复位 (⌘0)"),
            ("F / H / 点画面中央", "全屏 / 隐藏顶栏"),
            ("?", "打开/关闭快捷键说明"),
            ("Esc", "关闭浮层 / 复位缩放 / 返回")
        ]
        return ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture { showShortcutsSheet = false }

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("阅读器快捷键")
                        .font(.headline)
                    Spacer()
                    Button {
                        showShortcutsSheet = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                VStack(spacing: 8) {
                    ForEach(rows, id: \.0) { key, desc in
                        HStack {
                            Text(desc)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(key)
                                .font(.caption2.monospaced())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                    }
                }
            }
            .padding(20)
            .frame(width: 340)
            .foregroundStyle(vm.bgPreset.hudForeground)
            .adaptiveGlass(
                interactive: false,
                tint: vm.bgPreset.onDark ? Color.black.opacity(0.68) : Color.white.opacity(0.82),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(vm.bgPreset.onDark ? Color.white.opacity(0.16) : Color.black.opacity(0.10), lineWidth: 0.75)
            )
            .environment(\.colorScheme, vm.bgPreset.onDark ? .dark : .light)
            .adaptiveGlassFallbackShadow(color: .black.opacity(0.24), radius: 22, y: 8)
        }
    }
}
