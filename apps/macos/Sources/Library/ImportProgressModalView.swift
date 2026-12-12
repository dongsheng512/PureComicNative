import DesignSystem
import SwiftUI

struct ImportProgressModalView: View {
    let state: ImportModalState
    let onDismiss: () -> Void
    var onCancel: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @State private var ringRotation: Double = 0
    @State private var shimmerPhase: CGFloat = -0.45

    var body: some View {
        ZStack {
            Color.black
                .opacity(colorScheme == .dark ? 0.34 : 0.16)
                .ignoresSafeArea()
                .onTapGesture {
                    if !state.isInProgress {
                        onDismiss()
                    }
                }

            AdaptiveGlassContainer(spacing: 0) {
                VStack(spacing: 14) {
                    heroStage

                    VStack(spacing: 5) {
                        Text(state.title)
                            .font(.headline)

                        Text(state.subtitle)
                            .font(.callout.weight(.medium))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)

                        if let detail = state.detail, !detail.isEmpty {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                                .multilineTextAlignment(.center)
                        }
                    }

                    if state.isInProgress {
                        progressSection
                            .padding(.top, 2)
                        if state.phase == .importing, state.total > 1, let onCancel {
                            Button("取消") {
                                onCancel()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .padding(.top, 4)
                        }
                    } else if state.phase == .warning || state.phase == .failure {
                        Button("知道了") {
                            onDismiss()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                        .padding(.top, 2)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 22)
                .frame(width: 320)
                .adaptiveGlass(interactive: false, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                )
                .adaptiveGlassFallbackShadow(color: .black.opacity(0.22), radius: 24, y: 10)
                .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .onTapGesture {
                    if state.phase == .success {
                        onDismiss()
                    }
                }
            }
            .transition(.scale(scale: 0.94).combined(with: .opacity))
        }
        .animation(.spring(response: 0.30, dampingFraction: 0.86), value: state.phase)
        .onAppear {
            syncAnimations(active: state.isInProgress)
        }
        .onChange(of: state.isInProgress) { _, active in
            syncAnimations(active: active)
        }
    }

    private var heroStage: some View {
        ZStack {
            switch state.phase {
            case .scanning, .importing:
                Circle()
                    .fill(Color.accentColor.opacity(0.12))

                Circle()
                    .trim(from: 0.06, to: 0.72)
                    .stroke(
                        AngularGradient(
                            colors: [Color.accentColor.opacity(0.05), Color.accentColor],
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: 3.5, lineCap: .round)
                    )
                    .rotationEffect(.degrees(ringRotation))

                Image(systemName: state.phase == .scanning ? "folder.badge.questionmark" : "books.vertical.fill")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .symbolEffect(.pulse, isActive: true)

            case .success:
                Circle()
                    .fill(Color.green.opacity(0.15))
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(.green)
                    .symbolEffect(.bounce, value: state.phase)
                    .transition(.scale(scale: 0.55).combined(with: .opacity))

            case .warning:
                Circle()
                    .fill(Color.orange.opacity(0.15))
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 33))
                    .foregroundStyle(.orange)
                    .symbolEffect(.bounce, value: state.phase)
                    .transition(.scale(scale: 0.55).combined(with: .opacity))

            case .failure:
                Circle()
                    .fill(Color.red.opacity(0.15))
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(.red)
                    .symbolEffect(.bounce, value: state.phase)
                    .transition(.scale(scale: 0.55).combined(with: .opacity))
            }
        }
        .frame(width: 56, height: 56)
    }

    private var progressSection: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                let trackWidth = max(1, geo.size.width)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.10))

                    if state.isIndeterminate {
                        let barWidth = trackWidth * 0.42
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color.accentColor.opacity(0.25),
                                        Color.accentColor,
                                        Color.accentColor.opacity(0.25)
                                    ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: barWidth)
                            .offset(x: shimmerPhase * trackWidth)
                    } else {
                        Capsule()
                            .fill(Color.accentColor)
                            .frame(width: max(6, trackWidth * state.fraction))
                            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: state.fraction)
                    }
                }
                .clipShape(Capsule())
            }
            .frame(height: 5)

            if !state.isIndeterminate {
                Text("\(state.completed) / \(state.total)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func syncAnimations(active: Bool) {
        if active {
            ringRotation = 0
            shimmerPhase = -0.45
            withAnimation(.linear(duration: 1.05).repeatForever(autoreverses: false)) {
                ringRotation = 360
            }
            withAnimation(.easeInOut(duration: 1.15).repeatForever(autoreverses: true)) {
                shimmerPhase = 0.63
            }
        } else {
            withAnimation(.easeOut(duration: 0.2)) {
                ringRotation = 0
                shimmerPhase = -0.45
            }
        }
    }
}
