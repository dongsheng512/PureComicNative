import AppKit
import DesignSystem
import SwiftUI

extension ReaderRootView {
    private func runBareShortcut(_ action: () -> Void) {
        guard !isEditingPage, !ReaderKeyboardGuard.isTextInputActive() else { return }
        action()
    }

    private func performPresetAction(_ action: ReaderKeyPreset.KeyAction) {
        switch action {
        case .visualLeft: vm.stepVisual(left: true)
        case .visualRight: vm.stepVisual(left: false)
        case .stepForward: vm.step(1)
        case .stepBackward: vm.step(-1)
        }
    }

    private func runPresetKey(_ key: String) {
        runBareShortcut {
            if let action = vm.keyPreset.action(for: key) {
                performPresetAction(action)
            }
        }
    }

    var keyboardShortcutsLayer: some View {
        Group {
            Button("") { runBareShortcut { vm.stepVisual(left: true) } }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("") { runBareShortcut { vm.stepVisual(left: false) } }
                .keyboardShortcut(.rightArrow, modifiers: [])
            Button("") { runBareShortcut { vm.step(1) } }
                .keyboardShortcut(.space, modifiers: [])
            Button("") { runBareShortcut { vm.step(-1) } }
                .keyboardShortcut(.space, modifiers: .shift)
            Button("") { runBareShortcut { vm.step(-1) } }
                .keyboardShortcut(.delete, modifiers: [])
            Button("") { runBareShortcut { vm.goToPage(0) } }
                .keyboardShortcut(.home, modifiers: [])
            Button("") { runBareShortcut { vm.goToPage(max(0, vm.totalPages - 1)) } }
                .keyboardShortcut(.end, modifiers: [])
            Button("") { runBareShortcut { vm.setReadingMode(.single) } }
                .keyboardShortcut("1", modifiers: [])
            Button("") { runBareShortcut { vm.setReadingMode(.double) } }
                .keyboardShortcut("2", modifiers: [])
            Button("") { runBareShortcut { vm.setReadingMode(.webtoon) } }
                .keyboardShortcut("3", modifiers: [])
            Button("") { runBareShortcut { vm.setDirection(vm.direction == .ltr ? .rtl : .ltr) } }
                .keyboardShortcut("r", modifiers: [])
            Button("") { runBareShortcut { NSApp.keyWindow?.toggleFullScreen(nil) } }
                .keyboardShortcut("f", modifiers: [])
            Button("") {
                runBareShortcut {
                    if let action = vm.keyPreset.action(for: "h") {
                        performPresetAction(action)
                    } else {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            vm.toggleChrome()
                        }
                    }
                }
            }
            .keyboardShortcut("h", modifiers: [])
            Button("") { runPresetKey("a") }
                .keyboardShortcut("a", modifiers: [])
            Button("") { runPresetKey("d") }
                .keyboardShortcut("d", modifiers: [])
            Button("") { runPresetKey("w") }
                .keyboardShortcut("w", modifiers: [])
            Button("") { runPresetKey("s") }
                .keyboardShortcut("s", modifiers: [])
            Button("") { runPresetKey("l") }
                .keyboardShortcut("l", modifiers: [])
            Button("") { runPresetKey("k") }
                .keyboardShortcut("k", modifiers: [])
            Button("") { runPresetKey("j") }
                .keyboardShortcut("j", modifiers: [])
            Button("") { runPresetKey("z") }
                .keyboardShortcut("z", modifiers: [])
            Button("") { runPresetKey("x") }
                .keyboardShortcut("x", modifiers: [])
            Button("") {
                vm.toggleAiQuick()
            }
            .keyboardShortcut("a", modifiers: [.command, .shift])
            Button("") {
                runBareShortcut {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        showThumbnails.toggle()
                    }
                }
            }
            .keyboardShortcut("g", modifiers: [])
            Button("") {
                runBareShortcut {
                    withAnimation(.easeOut(duration: 0.16)) {
                        showShortcutsSheet.toggle()
                    }
                }
            }
            .keyboardShortcut("?", modifiers: [])
            Button("") { runBareShortcut { vm.resetZoom() } }
                .keyboardShortcut("0", modifiers: [])
            Button("") { vm.resetZoom() }
                .keyboardShortcut("0", modifiers: .command)
            Button("") { runBareShortcut { vm.setZoom(vm.zoomScale + 0.25) } }
                .keyboardShortcut("=", modifiers: [])
            Button("") { vm.setZoom(vm.zoomScale + 0.25) }
                .keyboardShortcut("=", modifiers: .command)
            Button("") { runBareShortcut { vm.setZoom(vm.zoomScale - 0.25) } }
                .keyboardShortcut("-", modifiers: [])
            Button("") { vm.setZoom(vm.zoomScale - 0.25) }
                .keyboardShortcut("-", modifiers: .command)
            Button("") {
                if isEditingPage {
                    isEditingPage = false
                    pageJumpFocused = false
                } else if ReaderKeyboardGuard.isTextInputActive() {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                } else if showShortcutsSheet {
                    showShortcutsSheet = false
                } else if showThumbnails {
                    showThumbnails = false
                } else if vm.showNextVolumePrompt {
                    vm.dismissNextVolumePrompt()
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

    var shortcutsOverlay: some View {
        let hideHint = vm.keyPreset == .vim ? "F / 点画面中央" : "F / H / 点画面中央"
        let rows: [(String, String)] = [
            (vm.keyPreset.turnKeysHint, "上一页 / 下一页"),
            ("Shift+Space / Backspace", "上一页"),
            ("Home / End", "首页 / 末页"),
            ("1 / 2 / 3", "单页 / 双页 / 竖读"),
            ("G", "打开/关闭缩略图、书签与目录"),
            ("⌘D", "添加/移除当前页书签"),
            ("⌘E", "导出当前页"),
            ("⌘⇧A", "一键开启/关闭 AI 增强"),
            ("C（按住）", "临时对比原图"),
            ("⌘+ / ⌘- / 捏合 / 双击", "缩放 / 复位 (⌘0)"),
            (hideHint, "全屏 / 隐藏顶栏"),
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
