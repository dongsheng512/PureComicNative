import AppKit
import DaemonClient
import DesignSystem
import SwiftUI

@MainActor
final class HoldCKeyMonitor {
    nonisolated(unsafe) private var keyMonitor: Any?
    nonisolated(unsafe) private var resignObserver: NSObjectProtocol?
    private var isHolding = false
    private var onChange: ((Bool) -> Void)?

    func start(
        canHandle: @escaping @MainActor () -> Bool,
        onChange: @escaping @MainActor (Bool) -> Void
    ) {
        stop()
        self.onChange = onChange
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            let mods = event.modifierFlags.intersection([.command, .control, .option])
            guard mods.isEmpty, event.charactersIgnoringModifiers?.lowercased() == "c" else {
                return event
            }
            let isDown = event.type == .keyDown
            let isRepeat = event.isARepeat
            let handled = MainActor.assumeIsolated {
                guard let self else { return false }
                if !isDown {
                    guard self.isHolding else { return false }
                    self.isHolding = false
                    self.onChange?(false)
                    return true
                }
                guard canHandle(), !ReaderKeyboardGuard.isTextInputActive() else {
                    return false
                }
                if !isRepeat {
                    self.isHolding = true
                    self.onChange?(true)
                }
                return true
            }
            return handled ? nil : event
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isHolding else { return }
                self.isHolding = false
                self.onChange?(false)
            }
        }
    }

    func stop() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
        if isHolding {
            isHolding = false
            onChange?(false)
        }
        onChange = nil
    }

    deinit {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
    }
}

public struct ReaderRootView: View {
    @Bindable var vm: ReaderViewModel

    @State var showSettingsPopover = false
    @State var showAiPopover = false
    @State var sliderValue: Double = 0
    @State var isDraggingSlider = false
    @State var isHoveringLeftEdge = false
    @State var isHoveringRightEdge = false
    @State var isFullScreen = false
    @State var showShortcutsSheet = false
    @State var showThumbnails = false
    @State var isEditingPage = false
    @State var pageJumpText = ""
    @FocusState var pageJumpFocused: Bool
    @State var draftEngineId: String = "apisr-coreml"
    @State var draftScale: Int = 2
    @State var draftNoise: Int = 0
    @State var draftHybridBwRouting: Bool = false
    @State var confirmingClearCache = false
    @State var clearConfirmTask: Task<Void, Never>?
    @State var hideTimerTask: Task<Void, Never>?
    @State var lastWakeChromeAt: ContinuousClock.Instant?
    @State var holdCMonitor = HoldCKeyMonitor()
    @Namespace var modeNamespace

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
                    cropRects: vm.canvasCropRects,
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
                } else {
                    // Preserve frameless window drag handle while HUD is auto-hidden
                    WindowDragArea()
                        .frame(height: 28)
                }
                Spacer()
                if vm.showNextVolumePrompt, let nextVol = vm.collectionContext?.nextVolume {
                    nextVolumePromptPill(nextVol)
                        .padding(.bottom, vm.isChromeHidden ? 24 : 10)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if !vm.isChromeHidden && vm.totalPages > 0 {
                    progressHud
                        .padding(.bottom, 20)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .ignoresSafeArea(.container, edges: .top)

            // Hold-C original comparison badge, AI busy progress pill, & edge boundary toast
            if vm.showOriginalComparison && vm.isShowingAnyEnhanced {
                VStack {
                    Text(compareOriginalBadgeText)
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
                        Text(enhancingStatusPillText)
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
            holdCMonitor.start(
                canHandle: {
                    !isEditingPage && NSApp.keyWindow != nil && (vm.hostWindow == nil || vm.hostWindow === NSApp.keyWindow)
                },
                onChange: { comparing in
                    vm.showOriginalComparison = comparing
                }
            )
        }
        .onDisappear {
            cancelAutoHide()
            holdCMonitor.stop()
        }
        .background {
            keyboardShortcutsLayer
        }
    }

    private func nextVolumePromptPill(_ nextVol: LibraryEntry) -> some View {
        HStack(spacing: 6) {
            Button {
                Task { await vm.switchToVolume(nextVol) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.right.circle.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("继续下一卷：\(nextVol.title)")
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.leading, 12)
                .padding(.trailing, 4)
                .frame(height: 30)
                .contentShape(Capsule())
                .hoverCapsuleHighlight()
            }
            .buttonStyle(.plain)

            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    vm.dismissNextVolumePrompt()
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(vm.bgPreset.onDark ? Color.white.opacity(0.75) : vm.bgPreset.hudForeground.opacity(0.65))
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
                    .hoverCapsuleHighlight()
            }
            .buttonStyle(.plain)
            .help("关闭提示 (Esc)")
            .padding(.trailing, 4)
        }
        .frame(maxWidth: 420)
        .frame(height: 36)
        .readerAdaptiveGlassCapsule(onDark: vm.bgPreset.onDark, interactive: true, accentTint: true)
    }

    private var compareOriginalBadgeText: String {
        if case .partial(let done, let total) = vm.visibleEnhanceState {
            return "正在对比原图（已增强 \(done)/\(total) 页）· 松开 C 恢复"
        }
        return "正在对比原图 · 松开 C 恢复增强"
    }

    private var enhancingStatusPillText: String {
        if case .partial(let done, let total) = vm.visibleEnhanceState {
            return "已增强 \(done)/\(total) 页 · 正在精修其余页…"
        }
        return "正在使用 \(vm.selectedProfile.displayName) 增强当前页…"
    }

    func wakeChrome() {
        let now = ContinuousClock.now
        if vm.isChromeHidden {
            withAnimation(.easeOut(duration: 0.18)) {
                vm.isChromeHidden = false
            }
            lastWakeChromeAt = now
            scheduleAutoHide()
            return
        }
        if let last = lastWakeChromeAt, now - last < .milliseconds(200) {
            return
        }
        lastWakeChromeAt = now
        scheduleAutoHide()
    }

    func cancelAutoHide() {
        hideTimerTask?.cancel()
        hideTimerTask = nil
    }

    func scheduleAutoHide() {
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
}
