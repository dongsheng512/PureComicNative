import AppKit
import DesignSystem
import SwiftUI

struct BeforeAfterCompareView: View {
    let beforeImage: NSImage
    let afterImage: NSImage
    var zoomScale: CGFloat = 1.0

    @State private var splitRatio: CGFloat = 0.5
    @State private var panOffset: CGSize = .zero
    @State private var panStartOffset: CGSize = .zero
    @State private var isPanning = false

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let h = max(1, geo.size.height)
            let dividerX = w * splitRatio

            ZStack {
                Image(nsImage: afterImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: w, height: h)
                    .scaleEffect(zoomScale)
                    .offset(panOffset)

                Image(nsImage: beforeImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: w, height: h)
                    .scaleEffect(zoomScale)
                    .offset(panOffset)
                    .mask(alignment: .leading) {
                        Rectangle()
                            .frame(width: dividerX, height: h)
                    }

                // Divider line + handle (isolated high-priority drag)
                ZStack {
                    Color.clear
                        .frame(width: 36, height: h)
                        .contentShape(Rectangle())

                    Rectangle()
                        .fill(Color.white.opacity(0.92))
                        .frame(width: 1.5, height: h)
                        .shadow(color: .black.opacity(0.45), radius: 2)

                    Circle()
                        .fill(Color.white)
                        .frame(width: 26, height: 26)
                        .overlay(
                            Image(systemName: "arrow.left.and.right")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.black)
                        )
                        .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
                }
                .position(x: dividerX, y: h / 2)
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .named("compareStage"))
                        .onChanged { value in
                            splitRatio = min(0.97, max(0.03, value.location.x / w))
                        }
                )
            }
            .coordinateSpace(name: "compareStage")
            .clipped()
            .overlay(alignment: .topLeading) {
                Text("原图")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .adaptiveGlassCapsule(interactive: false, tint: Color.black.opacity(0.5))
                    .foregroundStyle(.white)
                    .padding(12)
            }
            .overlay(alignment: .topTrailing) {
                Text("增强后")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .adaptiveGlassCapsule(interactive: false, tint: Color.accentColor.opacity(0.38))
                    .foregroundStyle(.white)
                    .padding(12)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if zoomScale > 1.02 {
                            if !isPanning {
                                isPanning = true
                                panStartOffset = panOffset
                            }
                            let maxX = max(0, w * (zoomScale - 1) / 2)
                            let maxY = max(0, h * (zoomScale - 1) / 2)
                            panOffset = CGSize(
                                width: min(maxX, max(-maxX, panStartOffset.width + value.translation.width)),
                                height: min(maxY, max(-maxY, panStartOffset.height + value.translation.height))
                            )
                        } else {
                            splitRatio = min(0.97, max(0.03, value.location.x / w))
                        }
                    }
                    .onEnded { _ in
                        isPanning = false
                    }
            )
            .onChange(of: zoomScale) { _, newZoom in
                if newZoom <= 1.02 {
                    withAnimation(.easeOut(duration: 0.18)) {
                        panOffset = .zero
                        panStartOffset = .zero
                    }
                }
            }
        }
    }
}
