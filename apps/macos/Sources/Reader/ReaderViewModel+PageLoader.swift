import AppKit
import DaemonClient
import DesignSystem
import Foundation

extension ReaderViewModel {
    public func clearThumbnails() {
        thumbnailBatchTask?.cancel()
        thumbnailBatchTask = nil
        pendingThumbnailIndexes.removeAll()
        thumbnailImages.removeAll()
    }

    // MARK: - Loading & Memory Hygiene

    func loadVisibleAndPreload() async {
        let visible = visibleIndexes
        guard !visible.isEmpty else { return }

        await ensurePagesLoaded(visible)
        evictDistantImages(center: pageIndex, radius: spread == .double ? 3 : 1)

        if fitMode == .smart && viewMode == .page {
            if let content = currentContentSize {
                smartWindow.applySmartFit(window: hostWindow, content: content, center: false)
            }
        }

        schedulePreloadAround(visible: visible)
        if aiEnhanceOn {
            scheduleAiSync()
        }
    }

    func ensurePagesLoaded(_ indexes: [Int]) async {
        let gen = sessionGeneration
        let src = sourcePath
        let jid = jobId
        let missing = indexes.filter { originalFiles[$0] == nil }.map { UInt32($0) }
        if !missing.isEmpty {
            do {
                let files = try await client.prepareReaderPages(
                    source: src,
                    jobId: jid,
                    pageIndexes: missing,
                    preferOriginal: false
                )
                guard sessionGeneration == gen, sourcePath == src else { return }
                for file in files {
                    originalFiles[Int(file.index)] = file
                }
                scheduleContentClassificationIfNeeded()
            } catch {
                guard sessionGeneration == gen, sourcePath == src else { return }
                errorMessage = error.localizedDescription
            }
        }
        guard sessionGeneration == gen, sourcePath == src else { return }
        if viewMode == .webtoon {
            await probeWebtoonPixelSizes(indexes: indexes, gen: gen, src: src)
            guard sessionGeneration == gen, sourcePath == src else { return }
        }
        await decodePages(indexes)
    }

    private func probeWebtoonPixelSizes(indexes: [Int], gen: UInt64, src: String) async {
        let targets: [(Int, String)] = indexes.compactMap { idx in
            guard pixelSizes[idx] == nil, let file = originalFiles[idx] else { return nil }
            return (idx, file.path)
        }
        guard !targets.isEmpty else { return }
        let probed = await withTaskGroup(of: (Int, CGSize?).self) { group in
            for (idx, path) in targets {
                group.addTask(priority: .userInitiated) {
                    (idx, ImageIODecoder.readPixelSize(url: URL(fileURLWithPath: path)))
                }
            }
            var out: [(Int, CGSize?)] = []
            for await pair in group {
                out.append(pair)
            }
            return out
        }
        guard sessionGeneration == gen, sourcePath == src else { return }
        var updatedSizes = pixelSizes
        var changed = false
        for (idx, size) in probed {
            if let size, updatedSizes[idx] == nil {
                updatedSizes[idx] = size
                changed = true
            }
        }
        if changed {
            pixelSizes = updatedSizes
        }
    }

    func decodePages(_ indexes: [Int]) async {
        let gen = sessionGeneration
        let src = sourcePath
        let isDouble = (viewMode == .page && spread == .double)
        let maxPx = ReaderCanvasMath.targetDecodeMaxPixel(
            viewportMaxPixel: viewportMaxPixel,
            zoomScale: zoomScale,
            isEnhanced: false,
            isDoubleSpread: isDouble
        )
        var work: [(Int, String, Bool)] = []
        for idx in indexes {
            guard let file = originalFiles[idx] else { continue }
            let needsSize = (pixelSizes[idx] == nil)
            // Skip decoding original bitmaps superseded by cached AI enhanced pages
            // unless the user is actively comparing originals.
            if aiEnhanceOn && !showOriginalComparison && enhancedImages[idx] != nil {
                if needsSize, let size = ImageIODecoder.readPixelSize(url: URL(fileURLWithPath: file.path)) {
                    pixelSizes[idx] = size
                }
                continue
            }
            if originalImages[idx] != nil {
                let decodedAt = decodedOriginalMaxPx[idx] ?? 0
                let naturalMax = pixelSizes[idx].map { max($0.width, $0.height) } ?? 0
                if decodedAt >= maxPx - 120 || (naturalMax > 0 && naturalMax <= decodedAt) {
                    if needsSize, let size = ImageIODecoder.readPixelSize(url: URL(fileURLWithPath: file.path)) {
                        pixelSizes[idx] = size
                    }
                    continue
                }
            }
            work.append((idx, file.path, needsSize))
        }
        if !work.isEmpty {
            let maxConcurrent = 4
            let results = await withTaskGroup(of: (Int, CGSize?, CGImage?).self) { group in
                var iter = work.makeIterator()
                for _ in 0..<min(maxConcurrent, work.count) {
                    if let item = iter.next() {
                        group.addTask(priority: .userInitiated) {
                            let url = URL(fileURLWithPath: item.1)
                            let size = item.2 ? ImageIODecoder.readPixelSize(url: url) : nil
                            let cg = ImageIODecoder.decodePageCGImage(url: url, maxPixelSize: maxPx)
                            return (item.0, size, cg)
                        }
                    }
                }
                var collected: [(Int, CGSize?, CGImage?)] = []
                while let done = await group.next() {
                    collected.append(done)
                    if let item = iter.next() {
                        group.addTask(priority: .userInitiated) {
                            let url = URL(fileURLWithPath: item.1)
                            let size = item.2 ? ImageIODecoder.readPixelSize(url: url) : nil
                            let cg = ImageIODecoder.decodePageCGImage(url: url, maxPixelSize: maxPx)
                            return (item.0, size, cg)
                        }
                    }
                }
                return collected
            }
            guard sessionGeneration == gen, sourcePath == src else { return }
            var updatedSizes = pixelSizes
            var sizesChanged = false
            for (idx, size, cg) in results {
                if let size, updatedSizes[idx] == nil {
                    updatedSizes[idx] = size
                    sizesChanged = true
                }
                if let cg {
                    originalImages[idx] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    decodedOriginalMaxPx[idx] = maxPx
                }
            }
            if sizesChanged {
                pixelSizes = updatedSizes
                if autoDetectWideSpread && viewMode == .page && spread == .double && totalPages > 0 {
                    let aligned = ReaderNavigation.alignIndex(
                        pageIndex,
                        spread: spread,
                        total: totalPages,
                        coverOffset: coverOffset,
                        widePages: activeWidePages
                    )
                    if aligned != pageIndex {
                        pageIndex = aligned
                    }
                }
            }
        }
        if autoCropMargins {
            scheduleCropDetection(for: indexes)
        }
        if !colorFilter.isIdentity {
            scheduleColorFilter(for: visibleIndexes)
        }
        updateLastValidSnapshot()
        if viewMode == .webtoon {
            evictWebtoonDistantImages(margin: 2)
        } else {
            evictDistantImages(center: pageIndex, radius: spread == .double ? 3 : 1)
        }
        if !work.isEmpty {
            MemoryPressureHelper.reclaimMallocPages()
        }
        if aiEnhanceOn {
            let uncachedVis = visibleIndexes.filter { enhancedFiles[$0] == nil && enhancedImages[$0] == nil }
            if !uncachedVis.isEmpty {
                generateInstantPreviews(for: uncachedVis)
            }
        }
    }

    func generateInstantPreviews(for indexes: [Int]) {
        guard aiEnhanceOn, MetalInstantEnhancer.shared.isAvailable else { return }
        let gen = sessionGeneration
        let src = sourcePath
        let targets: [(Int, CGImage)] = indexes.compactMap { idx in
            guard enhancedImages[idx] == nil,
                  instantPreviewImages[idx] == nil,
                  let orig = originalImages[idx],
                  let cg = orig.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                return nil
            }
            return (idx, cg)
        }
        guard !targets.isEmpty else { return }

        Task { @MainActor [weak self] in
            let enhanced = await withTaskGroup(of: (Int, CGImage?).self) { group in
                for (idx, cg) in targets {
                    group.addTask(priority: .userInitiated) {
                        (idx, MetalInstantEnhancer.shared.enhance(cgImage: cg))
                    }
                }
                var out: [(Int, CGImage?)] = []
                for await pair in group {
                    out.append(pair)
                }
                return out
            }
            guard let self,
                  self.aiEnhanceOn,
                  self.sessionGeneration == gen,
                  self.sourcePath == src else { return }
            var updated = false
            for (idx, cg) in enhanced {
                if let cg, self.enhancedImages[idx] == nil {
                    self.instantPreviewImages[idx] = NSImage(
                        cgImage: cg,
                        size: NSSize(width: cg.width, height: cg.height)
                    )
                    updated = true
                }
            }
            if updated {
                if !self.colorFilter.isIdentity {
                    self.scheduleColorFilter(for: self.visibleIndexes)
                }
                self.updateLastValidSnapshot()
                if self.isEnhancing && self.isShowingInstantPreviewForVisible {
                    self.enhanceMessage = "实时超清预览 · AI 精修中..."
                }
            }
        }
    }

    func decodeEnhancedPages(_ indexes: [Int]) async {
        let gen = sessionGeneration
        let src = sourcePath
        let isDouble = (viewMode == .page && spread == .double)
        let maxPx = ReaderCanvasMath.targetDecodeMaxPixel(
            viewportMaxPixel: viewportMaxPixel,
            zoomScale: zoomScale,
            isEnhanced: true,
            isDoubleSpread: isDouble
        )
        var work: [(Int, String)] = []
        for idx in indexes {
            guard let file = enhancedFiles[idx] else { continue }
            if enhancedImages[idx] != nil, (decodedEnhancedMaxPx[idx] ?? 0) >= maxPx - 120 {
                continue
            }
            work.append((idx, file.path))
        }
        if !work.isEmpty {
            let maxConcurrent = 4
            let results = await withTaskGroup(of: (Int, CGImage?).self) { group in
                var iter = work.makeIterator()
                for _ in 0..<min(maxConcurrent, work.count) {
                    if let item = iter.next() {
                        group.addTask(priority: .userInitiated) {
                            let cg = ImageIODecoder.decodePageCGImage(
                                url: URL(fileURLWithPath: item.1),
                                maxPixelSize: maxPx
                            )
                            return (item.0, cg)
                        }
                    }
                }
                var collected: [(Int, CGImage?)] = []
                while let done = await group.next() {
                    collected.append(done)
                    if let item = iter.next() {
                        group.addTask(priority: .userInitiated) {
                            let cg = ImageIODecoder.decodePageCGImage(
                                url: URL(fileURLWithPath: item.1),
                                maxPixelSize: maxPx
                            )
                            return (item.0, cg)
                        }
                    }
                }
                return collected
            }
            guard sessionGeneration == gen, sourcePath == src else { return }
            for (idx, cg) in results {
                if let cg {
                    enhancedImages[idx] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    decodedEnhancedMaxPx[idx] = maxPx
                    instantPreviewImages.removeValue(forKey: idx)
                }
            }
        }
        if autoCropMargins {
            scheduleCropDetection(for: indexes)
        }
        if !colorFilter.isIdentity {
            scheduleColorFilter(for: visibleIndexes)
        }
        updateLastValidSnapshot()
        if viewMode == .webtoon {
            evictWebtoonDistantImages(margin: 2)
        } else {
            evictDistantImages(center: pageIndex, radius: spread == .double ? 3 : 1)
        }
        if !work.isEmpty {
            MemoryPressureHelper.reclaimMallocPages()
        }
    }

    func evictDistantImages(center: Int, radius: Int) {
        let visSet = Set(visibleIndexes)
        let prevOrig = originalImages.count
        let prevEnh = enhancedImages.count
        let prevInst = instantPreviewImages.count
        originalImages = originalImages.filter { abs($0.key - center) <= radius || visSet.contains($0.key) }
        enhancedImages = enhancedImages.filter { abs($0.key - center) <= radius || visSet.contains($0.key) }
        instantPreviewImages = instantPreviewImages.filter { visSet.contains($0.key) }
        filteredImages = filteredImages.filter { visSet.contains($0.key) }
        filteredImageSourceIds = filteredImageSourceIds.filter { visSet.contains($0.key) }
        decodedOriginalMaxPx = decodedOriginalMaxPx.filter { abs($0.key - center) <= radius || visSet.contains($0.key) }
        decodedEnhancedMaxPx = decodedEnhancedMaxPx.filter { abs($0.key - center) <= radius || visSet.contains($0.key) }

        // Drop duplicate original bitmaps (including visible pages) once the AI enhanced
        // bitmap is cached; hold-C comparison reloads visible originals on demand (~15ms).
        if aiEnhanceOn && !showOriginalComparison {
            for idx in Array(originalImages.keys) where enhancedImages[idx] != nil {
                originalImages.removeValue(forKey: idx)
                decodedOriginalMaxPx.removeValue(forKey: idx)
            }
        }
        if originalImages.count < prevOrig || enhancedImages.count < prevEnh || instantPreviewImages.count < prevInst {
            MemoryPressureHelper.reclaimMallocPages()
        }
    }

    public func evictWebtoonDistantImages(margin: Int = 2) {
        guard let keep = WebtoonStripMath.retentionRange(
            visibleIndexes: Array(webtoonVisibleIndexes),
            fallbackCenter: pageIndex,
            pageCount: totalPages,
            margin: margin
        ) else { return }
        let visSet = Set(visibleIndexes)
        let prevOrig = originalImages.count
        let prevEnh = enhancedImages.count
        let prevInst = instantPreviewImages.count
        originalImages = originalImages.filter { keep.contains($0.key) }
        enhancedImages = enhancedImages.filter { keep.contains($0.key) }
        instantPreviewImages = instantPreviewImages.filter { visSet.contains($0.key) }
        filteredImages = filteredImages.filter { keep.contains($0.key) }
        filteredImageSourceIds = filteredImageSourceIds.filter { keep.contains($0.key) }
        decodedOriginalMaxPx = decodedOriginalMaxPx.filter { keep.contains($0.key) }
        decodedEnhancedMaxPx = decodedEnhancedMaxPx.filter { keep.contains($0.key) }

        if aiEnhanceOn && !showOriginalComparison {
            for idx in Array(originalImages.keys) where enhancedImages[idx] != nil {
                originalImages.removeValue(forKey: idx)
                decodedOriginalMaxPx.removeValue(forKey: idx)
            }
        }
        if originalImages.count < prevOrig || enhancedImages.count < prevEnh || instantPreviewImages.count < prevInst {
            MemoryPressureHelper.reclaimMallocPages()
        }
    }

    // MARK: - Thumbnail Drawer Batch Loader

    public func requestThumbnail(for index: Int) {
        guard index >= 0, index < totalPages, thumbnailImages[index] == nil else { return }
        pendingThumbnailIndexes.insert(index)
        thumbnailBatchTask?.cancel()

        let gen = sessionGeneration
        let src = sourcePath
        let jid = jobId
        let center = pageIndex
        thumbnailBatchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(35))
            guard !Task.isCancelled,
                  let self,
                  self.sessionGeneration == gen,
                  self.sourcePath == src,
                  !self.pendingThumbnailIndexes.isEmpty else { return }
            let batch = self.pendingThumbnailIndexes.sorted()
            self.pendingThumbnailIndexes.removeAll()

            let missingFiles = batch.filter { self.originalFiles[$0] == nil }.map { UInt32($0) }
            if !missingFiles.isEmpty {
                if let files = try? await self.client.prepareReaderPages(
                    source: src,
                    jobId: jid,
                    pageIndexes: missingFiles,
                    preferOriginal: false
                ) {
                    guard !Task.isCancelled,
                          self.sessionGeneration == gen,
                          self.sourcePath == src else { return }
                    for f in files {
                        self.originalFiles[Int(f.index)] = f
                    }
                }
            }
            guard !Task.isCancelled,
                  self.sessionGeneration == gen,
                  self.sourcePath == src else { return }

            let thumbWork: [(Int, String)] = batch.compactMap { idx in
                guard self.thumbnailImages[idx] == nil, let file = self.originalFiles[idx] else { return nil }
                return (idx, file.path)
            }
            if !thumbWork.isEmpty {
                let maxConcurrent = 6
                let decoded = await withTaskGroup(of: (Int, CGImage?).self) { group in
                    var iter = thumbWork.makeIterator()
                    for _ in 0..<min(maxConcurrent, thumbWork.count) {
                        if let item = iter.next() {
                            group.addTask(priority: .utility) {
                                let cg = ImageIODecoder.decodeThumbnailCGImage(
                                    url: URL(fileURLWithPath: item.1),
                                    maxPixelSize: 280
                                )
                                return (item.0, cg)
                            }
                        }
                    }
                    var collected: [(Int, CGImage?)] = []
                    while let done = await group.next() {
                        collected.append(done)
                        if let item = iter.next() {
                            group.addTask(priority: .utility) {
                                let cg = ImageIODecoder.decodeThumbnailCGImage(
                                    url: URL(fileURLWithPath: item.1),
                                    maxPixelSize: 280
                                )
                                return (item.0, cg)
                            }
                        }
                    }
                    return collected
                }
                guard !Task.isCancelled,
                      self.sessionGeneration == gen,
                      self.sourcePath == src else { return }
                for (idx, cg) in decoded {
                    if let cg {
                        self.thumbnailImages[idx] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    }
                }
            }

            if self.thumbnailImages.count > 80 {
                let keep = Set(self.thumbnailImages.keys.sorted { abs($0 - center) < abs($1 - center) }.prefix(60))
                self.thumbnailImages = self.thumbnailImages.filter { keep.contains($0.key) }
            }
        }
    }

    func schedulePreloadAround(visible: [Int]) {
        preloadTask?.cancel()
        guard let lastVisible = visible.last, let firstVisible = visible.first else { return }
        let total = totalPages
        var candidates: [UInt32] = []
        if firstVisible - 1 >= 0 {
            candidates.append(UInt32(firstVisible - 1))
        }
        for offset in 1...4 {
            let idx = lastVisible + offset
            if idx < total {
                candidates.append(UInt32(idx))
            }
        }
        let neededFiles = candidates.filter { originalFiles[Int($0)] == nil }
        let decodeTargets = ReaderAiPrefetchPlanner.directionalPreloadIndexes(
            visible: visible,
            pageIndex: pageIndex,
            direction: lastNavigationDir,
            viewMode: viewMode,
            spread: spread,
            totalPages: total,
            coverOffset: coverOffset,
            widePages: activeWidePages
        )
        let neighborDecode = decodeTargets.filter { idx in
            originalImages[idx] == nil && !(aiEnhanceOn && !showOriginalComparison && enhancedImages[idx] != nil)
        }
        guard !neededFiles.isEmpty || !neighborDecode.isEmpty else { return }

        let gen = sessionGeneration
        let src = sourcePath
        let jid = jobId
        preloadTask = Task { [weak self] in
            guard let self else { return }
            if !neededFiles.isEmpty {
                if let files = try? await self.client.prepareReaderPages(
                    source: src,
                    jobId: jid,
                    pageIndexes: neededFiles,
                    preferOriginal: false
                ) {
                    guard !Task.isCancelled,
                          self.sessionGeneration == gen,
                          self.sourcePath == src else { return }
                    for f in files {
                        self.originalFiles[Int(f.index)] = f
                    }
                    self.scheduleContentClassificationIfNeeded()
                }
            }
            guard !Task.isCancelled,
                  self.sessionGeneration == gen,
                  self.sourcePath == src else { return }
            let toDecode = decodeTargets.filter { idx in
                self.originalImages[idx] == nil && !(self.aiEnhanceOn && !self.showOriginalComparison && self.enhancedImages[idx] != nil)
            }
            if !toDecode.isEmpty {
                await self.decodePages(toDecode)
            }
        }
    }
}
