import DaemonClient
import Foundation

extension ReaderViewModel {
    public func updateViewportMaxPixel(_ maxPx: CGFloat) {
        let clamped = max(640, maxPx)
        guard abs(clamped - viewportMaxPixel) > 160 else {
            viewportMaxPixel = clamped
            return
        }
        viewportMaxPixel = clamped
        Task { await decodePages(visibleIndexes) }
    }


    public func showEdgeToast(_ text: String) {
        edgeToastTask?.cancel()
        edgeToast = text
        edgeToastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled, let self else { return }
            self.edgeToast = nil
        }
    }


    func saveCurrentPref(persistView: Bool = false) {
        guard !sourcePath.isEmpty else { return }
        let pref = BookReaderPref(
            pageIndex: pageIndex,
            spread: spread,
            direction: direction,
            fit: fitMode,
            view: (persistView || hasExplicitViewPref || viewMode == .webtoon) ? viewMode : nil,
            coverOffset: coverOffset,
            aiEngineId: bookAiEngineId,
            aiScale: bookAiScale,
            aiNoise: bookAiNoise,
            bookmarks: bookmarks.sorted(),
            autoCropMargins: autoCropMargins,
            autoDetectWideSpread: autoDetectWideSpread
        )
        ReaderPrefsStore.saveBookPref(pref, source: sourcePath)
    }

    func scheduleTouchLibrary() {
        guard shouldTouchLibrary, !sourcePath.isEmpty else { return }
        touchTask?.cancel()
        let src = sourcePath
        let page = UInt32(max(0, pageIndex))
        touchTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            try? await self.client.touchLibrary(path: src, page: page)
        }
    }
}
