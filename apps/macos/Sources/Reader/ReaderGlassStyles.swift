import AppKit
import DaemonClient
import DesignSystem
import SwiftUI

extension View {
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

struct PopoverWindowAppearanceView: NSViewRepresentable {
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
