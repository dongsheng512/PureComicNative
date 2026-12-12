import DesignSystem
import SwiftUI

extension ReaderRootView {
    var progressHud: some View {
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

    var hudPageLabel: String {
        if vm.viewMode == .page {
            let vis = vm.visibleIndexes
            if vis.count >= 2 {
                return "\(vis[0] + 1)–\(vis[1] + 1) / \(vm.totalPages)"
            }
        }
        return "\(vm.pageIndex + 1) / \(vm.totalPages)"
    }

}
