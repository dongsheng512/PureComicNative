import AppKit
import SwiftUI

private final class WindowTrackingNSView: NSView {
    var onUpdate: ((NSWindow?, CGFloat) -> Void)?
    private var lastReportedScale: CGFloat = 0

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        report()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        report()
    }

    func report() {
        let scale = window?.backingScaleFactor ?? window?.screen?.backingScaleFactor ?? 2.0
        if window != nil || abs(scale - lastReportedScale) > 0.01 {
            lastReportedScale = scale
            onUpdate?(window, scale)
        }
    }
}

private struct WindowBgSyncView: NSViewRepresentable {
    let bgColor: NSColor
    let onWindowAvailable: (NSWindow?, CGFloat) -> Void

    func makeNSView(context: Context) -> WindowTrackingNSView {
        let view = WindowTrackingNSView()
        view.onUpdate = { [bgColor] win, scale in
            if let win, win.backgroundColor != bgColor {
                win.backgroundColor = bgColor
            }
            onWindowAvailable(win, scale)
        }
        DispatchQueue.main.async { [weak view] in
            view?.report()
        }
        return view
    }

    func updateNSView(_ nsView: WindowTrackingNSView, context: Context) {
        nsView.onUpdate = { [bgColor] win, scale in
            if let win, win.backgroundColor != bgColor {
                win.backgroundColor = bgColor
            }
            onWindowAvailable(win, scale)
        }
        if let win = nsView.window, win.backgroundColor != bgColor {
            win.backgroundColor = bgColor
        }
        nsView.report()
    }
}

struct WebtoonStripView: View {
    @Bindable var vm: ReaderViewModel
    @State private var backingScale: CGFloat = 2.0

    var body: some View {
        GeometryReader { geo in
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
            WindowBgSyncView(bgColor: vm.bgPreset.nsColor) { win, scale in
                vm.hostWindow = win
                if abs(backingScale - scale) > 0.01 {
                    backingScale = scale
                }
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
