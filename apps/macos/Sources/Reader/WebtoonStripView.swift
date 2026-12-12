import AppKit
import SwiftUI

private struct WindowBgSyncView: NSViewRepresentable {
    let bgColor: NSColor
    let onWindowAvailable: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            view?.window?.backgroundColor = bgColor
            onWindowAvailable(view?.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        nsView.window?.backgroundColor = bgColor
        onWindowAvailable(nsView.window)
    }
}

struct WebtoonStripView: View {
    @Bindable var vm: ReaderViewModel

    var body: some View {
        GeometryReader { geo in
            let backingScale = NSScreen.main?.backingScaleFactor ?? 2.0
            let columnWidth = WebtoonStripMath.stripColumnWidth(
                viewportWidth: geo.size.width,
                maxWidth: vm.webtoonMaxWidth,
                naturalWidth: vm.webtoonNaturalWidth,
                backingScale: backingScale
            )
            let viewportMaxPx = max(columnWidth * backingScale, geo.size.height * backingScale)

            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(0..<vm.totalPages, id: \.self) { index in
                            let aspect = aspectRatio(for: index)
                            let itemHeight = max(120, round(columnWidth * aspect))

                            Group {
                                if let image = vm.displayImage(for: index) {
                                    Image(nsImage: image)
                                        .resizable()
                                        .aspectRatio(contentMode: .fit)
                                        .frame(width: columnWidth, height: itemHeight)
                                } else {
                                    ZStack {
                                        vm.bgPreset.swiftUIColor
                                        ProgressView()
                                            .controlSize(.small)
                                    }
                                    .frame(width: columnWidth, height: itemHeight)
                                }
                            }
                            .id(index)
                            .onAppear {
                                vm.webtoonItemAppeared(index)
                            }
                            .onDisappear {
                                vm.webtoonItemDisappeared(index)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: vm.webtoonScrollTarget) { _, target in
                    if let target {
                        proxy.scrollTo(target, anchor: .top)
                        vm.webtoonScrollTarget = nil
                    }
                }
            }
            .onChange(of: viewportMaxPx, initial: true) { _, newPx in
                vm.updateViewportMaxPixel(newPx)
            }
        }
        .background(vm.bgPreset.swiftUIColor)
        .background(
            WindowBgSyncView(bgColor: vm.bgPreset.nsColor) { win in
                vm.hostWindow = win
            }
        )
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.18)) {
                vm.toggleChrome()
            }
        }
    }

    private func aspectRatio(for index: Int) -> CGFloat {
        if let s = vm.pixelSizes[index], s.width > 0, s.height > 0 {
            return s.height / s.width
        }
        return vm.estimatedWebtoonAspect
    }
}
