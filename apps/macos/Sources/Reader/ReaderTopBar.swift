import AppKit
import DaemonClient
import DesignSystem
import SwiftUI

extension ReaderRootView {
    var floatingTopBar: some View {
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

                                if let ctx = vm.collectionContext, !ctx.volumes.isEmpty {
                                    Menu {
                                        Text(ctx.collectionTitle)
                                        Divider()
                                        ForEach(Array(ctx.volumes.enumerated()), id: \.element.id) { idx, vol in
                                            Button {
                                                Task { await vm.switchToVolume(vol) }
                                            } label: {
                                                if idx == ctx.currentIndex {
                                                    Label("\(idx + 1). \(vol.title)", systemImage: "checkmark")
                                                } else {
                                                    Text("\(idx + 1). \(vol.title)")
                                                }
                                            }
                                        }
                                    } label: {
                                        HStack(spacing: 4) {
                                            Text(vm.bookTitle)
                                                .font(.system(size: 12.5, weight: .medium))
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                            Image(systemName: "chevron.down")
                                                .font(.system(size: 9, weight: .bold))
                                                .foregroundStyle(vm.bgPreset.onDark ? Color.white.opacity(0.70) : vm.bgPreset.hudForeground.opacity(0.60))
                                        }
                                        .frame(maxWidth: 190, alignment: .leading)
                                        .padding(.horizontal, 8)
                                        .frame(height: 28)
                                        .contentShape(Capsule())
                                    }
                                    .menuStyle(.borderlessButton)
                                    .menuIndicator(.hidden)
                                    .help("切换合集「\(ctx.collectionTitle)」中的卷目")
                                } else {
                                    Text(vm.bookTitle)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .frame(maxWidth: 190, alignment: .leading)
                                        .padding(.horizontal, 8)
                                }
                            }
                        }
                        .padding(.horizontal, 4)
                        .frame(height: 34)
                        .readerAdaptiveGlassCapsule(onDark: vm.bgPreset.onDark, interactive: true)

                        Spacer()

                        // Trailing unified adaptive glass capsule: Bookmark | Export | Thumbnails | Settings | AI | Full Screen
                        HStack(spacing: 2) {
                            let bookmarked = vm.isBookmarked(vm.pageIndex)
                            Button {
                                vm.toggleBookmark()
                                wakeChrome()
                            } label: {
                                Image(systemName: bookmarked ? "bookmark.fill" : "bookmark")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(bookmarked ? (vm.bgPreset.onDark ? Color(nsColor: .systemCyan) : Color.accentColor) : vm.bgPreset.hudForeground)
                                    .frame(width: 30, height: 28)
                                    .contentShape(Capsule())
                                    .hoverCapsuleHighlight()
                            }
                            .buttonStyle(.plain)
                            .help(bookmarked ? "移除书签 (⌘D)" : "添加书签 (⌘D)")

                            Button {
                                vm.exportCurrentPage()
                                wakeChrome()
                            } label: {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .frame(width: 30, height: 28)
                                    .contentShape(Capsule())
                                    .hoverCapsuleHighlight()
                            }
                            .buttonStyle(.plain)
                            .help("导出当前页 (⌘E)")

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
                                        if vm.aiEnhanceOn && vm.isEnhancing && !vm.isShowingAnyEnhanced {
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
                                    draftScale = Int(vm.selectedProfile.clampedScale(UInt8(clamping: vm.enhanceScale)))
                                    draftNoise = vm.enhanceNoise
                                    draftHybridBwRouting = vm.hybridBwRouting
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

    var edgeTurnOverlays: some View {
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

}
