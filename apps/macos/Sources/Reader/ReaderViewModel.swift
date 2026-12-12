import AppKit
import DaemonClient
import DesignSystem
import Foundation
import Observation

@MainActor
@Observable
public final class ReaderViewModel {
    public let client: DaemonClient
    public var onBackToLibrary: (() async -> Void)?

    public var sourcePath: String = ""
    public var bookTitle: String = ""
    public var jobId: String?
    public var readerState: ReaderState?

    public var pageIndex: Int = 0
    public var viewMode: ReaderViewMode = .page
    public var spread: SpreadMode = .single
    public var direction: ReadDirection = .ltr
    public var fitMode: FitMode = .screen
    public var coverOffset: Bool = false

    public var bgPreset: ReaderBgId {
        didSet { ReaderPrefsStore.saveBg(bgPreset) }
    }
    public var webtoonMaxWidth: CGFloat {
        didSet { ReaderPrefsStore.saveWebtoonMaxWidth(webtoonMaxWidth) }
    }

    public var zoomScale: CGFloat = 1.0
    public var isChromeHidden: Bool = false

    // Page & Image Caches
    public var originalFiles: [Int: ReaderPageFile] = [:]
    public var originalImages: [Int: NSImage] = [:]
    public var enhancedFiles: [Int: ReaderPageFile] = [:]
    public var enhancedImages: [Int: NSImage] = [:]
    public var instantPreviewImages: [Int: NSImage] = [:]
    public var pixelSizes: [Int: CGSize] = [:]

    // Webtoon virtual strip tracking
    public var webtoonVisibleIndexes: Set<Int> = []
    public var webtoonScrollTarget: Int?

    // Core ML Reader AI Pipeline
    public var engines: [EngineInfo] = []
    public var selectedEngineId: String {
        didSet {
            ReaderPrefsStore.saveEngineId(selectedEngineId)
            handleAiSettingsChanged()
        }
    }
    public var aiEnhanceOn: Bool {
        didSet {
            ReaderPrefsStore.saveAiEnhanceOn(aiEnhanceOn)
            handleAiToggleChanged()
        }
    }
    public var enhanceNoise: Int {
        didSet {
            ReaderPrefsStore.saveEnhanceNoise(enhanceNoise)
            handleAiSettingsChanged()
        }
    }
    public var showOriginalComparison: Bool = false
    public var isEnhancing: Bool = false
    public var enhanceMessage: String?
    public var enhanceCacheStats: EnhanceCacheStats?
    public var errorMessage: String?
    public var edgeToast: String?
    public private(set) var lastValidPageImages: [NSImage] = []
    public var thumbnailImages: [Int: NSImage] = [:]
    public var displayStyle: ReaderDisplayStyle {
        didSet { ReaderPrefsStore.saveDisplayStyle(displayStyle) }
    }

    public let smartWindow = SmartWindowController()
    public weak var hostWindow: NSWindow?

    private var shouldTouchLibrary = false
    private var hasExplicitViewPref = false
    private var viewportMaxPixel: CGFloat = 2048
    private var decodedOriginalMaxPx: [Int: CGFloat] = [:]
    private var decodedEnhancedMaxPx: [Int: CGFloat] = [:]
    private var touchTask: Task<Void, Never>?
    private var preloadTask: Task<Void, Never>?
    private var aiSyncTask: Task<Void, Never>?
    private var edgeToastTask: Task<Void, Never>?
    private var thumbnailBatchTask: Task<Void, Never>?
    private var pendingThumbnailIndexes: Set<Int> = []
    private var aiGeneration: UInt64 = 0
    private var inFlightAiPages: Set<Int> = []
    private var inFlightAiSignature: String = ""
    private var needsAiResyncAfterInFlight = false

    public init(client: DaemonClient) {
        self.client = client
        self.bgPreset = ReaderPrefsStore.loadBg()
        self.displayStyle = ReaderPrefsStore.loadDisplayStyle()
        self.selectedEngineId = ReaderPrefsStore.loadEngineId()
        self.aiEnhanceOn = ReaderPrefsStore.loadAiEnhanceOn()
        self.enhanceNoise = ReaderPrefsStore.loadEnhanceNoise()
        self.webtoonMaxWidth = ReaderPrefsStore.loadWebtoonMaxWidth()
    }

    public var totalPages: Int {
        Int(readerState?.pageCount ?? 0)
    }

    public var readingModeChoice: ReadingModeChoice {
        if viewMode == .webtoon { return .webtoon }
        return spread == .double ? .double : .single
    }

    public var visibleIndexes: [Int] {
        if viewMode == .webtoon {
            if !webtoonVisibleIndexes.isEmpty {
                return webtoonVisibleIndexes.sorted()
            }
            return ReaderNavigation.visiblePageIndexes(index: pageIndex, spread: .single, total: totalPages)
        }
        return ReaderNavigation.visiblePageIndexes(
            index: pageIndex,
            spread: spread,
            total: totalPages,
            coverOffset: coverOffset
        )
    }

    public var visibleImages: [NSImage] {
        visibleIndexes.compactMap { displayImage(for: $0) }
    }

    public var canvasDisplayImages: [NSImage] {
        let current = visibleImages
        return current.isEmpty ? lastValidPageImages : current
    }

    public var isShowingEnhanced: Bool {
        aiEnhanceOn && !visibleIndexes.isEmpty && visibleIndexes.allSatisfy { enhancedImages[$0] != nil }
    }

    public var estimatedWebtoonAspect: CGFloat {
        let aspects = pixelSizes.values.compactMap { s -> CGFloat? in
            guard s.width > 0, s.height > 0 else { return nil }
            return s.height / s.width
        }
        return WebtoonStripMath.medianSample(aspects) ?? WebtoonStripMath.defaultAspect
    }

    public var webtoonNaturalWidth: CGFloat? {
        let widths = pixelSizes.values.map(\.width).filter { $0 > 0 }
        return WebtoonStripMath.medianSample(widths)
    }

    public var currentContentSize: ContentSize? {
        let sizes = visibleIndexes.compactMap { idx -> ContentSize? in
            guard let s = pixelSizes[idx] else { return nil }
            return ContentSize(width: s.width, height: s.height)
        }
        guard !sizes.isEmpty else { return nil }
        let estimateDouble = spread == .double && sizes.count == 1 && pageIndex == 0 && !coverOffset
        return SmartWindowFitMath.measurePageContent(
            sizes: sizes,
            spread: spread,
            estimateDoubleFromSingle: estimateDouble
        )
    }

    public var isShowingInstantPreviewForVisible: Bool {
        guard aiEnhanceOn, !showOriginalComparison else { return false }
        return visibleIndexes.contains { enhancedImages[$0] == nil && instantPreviewImages[$0] != nil }
    }

    public func displayImage(for index: Int) -> NSImage? {
        if aiEnhanceOn && !showOriginalComparison {
            if let enh = enhancedImages[index] {
                return enh
            }
            if let instant = instantPreviewImages[index] {
                return instant
            }
        }
        return originalImages[index]
    }

    public var engineProfiles: [EngineProfile] {
        EngineCatalog.profiles(from: engines)
    }

    public var selectedProfile: EngineProfile {
        EngineCatalog.profile(id: selectedEngineId, in: engines)
    }

    public func currentEnhanceOptions() -> EnhanceOptionsDto {
        let profile = selectedProfile
        return EnhanceOptionsDto(
            preset: "balanced",
            scale: profile.defaultScale,
            noiseLevel: profile.clampedNoise(Int8(enhanceNoise)),
            engine: profile.id
        )
    }

    public func toggleAiQuick() {
        aiEnhanceOn.toggle()
        if aiEnhanceOn {
            showEdgeToast("已开启 AI 增强 · \(selectedProfile.displayName)")
        } else {
            showEdgeToast("已关闭 AI 增强")
        }
    }

    public func applyAiConfig(engineId: String, noise: Int, enableIfOff: Bool) {
        let normalized = EngineCatalog.normalizeEngineId(engineId)
        let profile = EngineCatalog.profile(id: normalized, in: engines)
        let targetNoise = Int(profile.clampedNoise(Int8(noise)) ?? Int8(noise))

        let engineChanged = (selectedEngineId != normalized)
        let noiseChanged = profile.supportsNoise && (enhanceNoise != targetNoise)

        if engineChanged {
            selectedEngineId = normalized
        }
        if noiseChanged {
            enhanceNoise = targetNoise
        }
        if enableIfOff && !aiEnhanceOn {
            aiEnhanceOn = true
        } else if (engineChanged || noiseChanged) && aiEnhanceOn {
            scheduleAiSync()
        }
    }

    public func open(
        entry: LibraryEntry?,
        sourcePath: String,
        title: String,
        jobId: String?
    ) async {
        self.sourcePath = sourcePath
        self.bookTitle = title
        self.jobId = jobId
        self.shouldTouchLibrary = (entry != nil)

        let savedPref = ReaderPrefsStore.loadBookPref(source: sourcePath)
        self.spread = savedPref.spread
        self.direction = savedPref.direction
        self.fitMode = savedPref.fit
        self.coverOffset = savedPref.coverOffset
        self.hasExplicitViewPref = (savedPref.view != nil)
        self.viewMode = savedPref.view ?? .page
        self.zoomScale = 1.0
        self.isChromeHidden = false
        self.showOriginalComparison = false

        let initialPage = entry.map { Int($0.lastReadPage) } ?? savedPref.pageIndex
        self.originalFiles.removeAll()
        self.originalImages.removeAll()
        self.enhancedFiles.removeAll()
        self.enhancedImages.removeAll()
        self.instantPreviewImages.removeAll()
        self.decodedOriginalMaxPx.removeAll()
        self.decodedEnhancedMaxPx.removeAll()
        self.lastValidPageImages.removeAll()
        self.thumbnailBatchTask?.cancel()
        self.thumbnailBatchTask = nil
        self.pendingThumbnailIndexes.removeAll()
        self.thumbnailImages.removeAll()
        self.pixelSizes.removeAll()
        self.webtoonVisibleIndexes.removeAll()
        self.webtoonScrollTarget = nil
        self.errorMessage = nil
        self.enhanceMessage = nil
        self.edgeToast = nil

        if engines.isEmpty {
            await loadEngines()
        }

        do {
            let state = try await client.getReaderState(source: sourcePath, jobId: jobId)
            self.readerState = state

            if !hasExplicitViewPref && WebtoonDetect.shouldDefaultWebtoon(pageNames: state.pages.map(\.name)) {
                self.viewMode = .webtoon
            }

            let activeSpread: SpreadMode = self.viewMode == .webtoon ? .single : self.spread
            self.pageIndex = ReaderNavigation.alignIndex(
                initialPage,
                spread: activeSpread,
                total: Int(state.pageCount),
                coverOffset: self.coverOffset
            )

            if self.viewMode == .webtoon && self.pageIndex > 0 {
                self.webtoonScrollTarget = self.pageIndex
            }

            if self.aiEnhanceOn {
                Task { [weak self] in
                    guard let self else { return }
                    try? await self.client.preheatReaderEngine(options: self.currentEnhanceOptions())
                }
            }

            if self.viewMode == .page {
                await loadVisibleAndPreload()
            } else {
                let initialWindow = WebtoonStripMath.expandStripPrefetch(
                    indexes: [self.pageIndex],
                    pageCount: Int(state.pageCount),
                    extra: 2
                )
                await ensurePagesLoaded(initialWindow)
                if self.aiEnhanceOn {
                    scheduleAiSync()
                }
            }
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }

    public func loadEngines() async {
        guard let list = try? await client.listEngines() else { return }
        engines = list
        let profiles = engineProfiles
        let normalized = EngineCatalog.normalizeEngineId(selectedEngineId)
        if let match = profiles.first(where: { $0.id == normalized && $0.available }) {
            selectedEngineId = match.id
        } else if let firstReady = profiles.first(where: { $0.available }) {
            selectedEngineId = firstReady.id
        }
    }

    public func updateViewportMaxPixel(_ maxPx: CGFloat) {
        let clamped = max(640, maxPx)
        guard abs(clamped - viewportMaxPixel) > 160 else {
            viewportMaxPixel = clamped
            return
        }
        viewportMaxPixel = clamped
        Task { await decodePages(visibleIndexes) }
    }

    // MARK: - Navigation & Settings

    public func setReadingMode(_ choice: ReadingModeChoice) {
        let target = ReaderNavigation.readingModeTarget(
            choice: choice,
            currentIndex: pageIndex,
            total: totalPages,
            coverOffset: coverOffset
        )
        let prevView = viewMode
        viewMode = target.view
        if let newSpread = target.spread {
            spread = newSpread
        }
        pageIndex = target.index
        hasExplicitViewPref = true
        zoomScale = 1.0

        if viewMode == .webtoon {
            smartWindow.restoreIfNeeded(window: hostWindow)
            webtoonVisibleIndexes = [pageIndex]
            webtoonScrollTarget = pageIndex
        } else if prevView == .webtoon && fitMode == .smart {
            applySmartFitNow(center: false)
        }

        saveCurrentPref(persistView: true)
        Task {
            if viewMode == .page {
                await loadVisibleAndPreload()
            } else {
                let win = WebtoonStripMath.expandStripPrefetch(indexes: [pageIndex], pageCount: totalPages, extra: 2)
                await ensurePagesLoaded(win)
                if aiEnhanceOn { scheduleAiSync() }
            }
        }
    }

    public func goToPage(_ target: Int) {
        guard totalPages > 0 else { return }
        let activeSpread: SpreadMode = viewMode == .webtoon ? .single : spread
        let aligned = ReaderNavigation.alignIndex(
            target,
            spread: activeSpread,
            total: totalPages,
            coverOffset: coverOffset
        )
        if viewMode == .webtoon {
            pageIndex = aligned
            webtoonScrollTarget = aligned
            saveCurrentPref()
            scheduleTouchLibrary()
            return
        }
        guard aligned != pageIndex || visibleImages.isEmpty else { return }
        pageIndex = aligned
        zoomScale = 1.0
        saveCurrentPref()
        scheduleTouchLibrary()
        Task { await loadVisibleAndPreload() }
    }

    public func step(_ dir: Int) {
        let activeSpread: SpreadMode = viewMode == .webtoon ? .single : spread
        let next = ReaderNavigation.stepIndex(
            index: pageIndex,
            dir: dir,
            spread: activeSpread,
            total: totalPages,
            coverOffset: coverOffset
        )
        if next != pageIndex {
            goToPage(next)
        } else if totalPages > 0 {
            showEdgeToast(dir < 0 ? "已是第一页" : "已是最后一页")
        }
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

    public func stepVisual(left: Bool) {
        let dir = (direction == .rtl) ? (left ? 1 : -1) : (left ? -1 : 1)
        step(dir)
    }

    public func setSpread(_ newSpread: SpreadMode) {
        setReadingMode(newSpread == .double ? .double : .single)
    }

    public func setDirection(_ newDir: ReadDirection) {
        guard newDir != direction else { return }
        direction = newDir
        saveCurrentPref()
    }

    public func setCoverOffset(_ enabled: Bool) {
        guard enabled != coverOffset else { return }
        coverOffset = enabled
        pageIndex = ReaderNavigation.alignIndex(
            pageIndex,
            spread: spread,
            total: totalPages,
            coverOffset: enabled
        )
        saveCurrentPref()
        Task { await loadVisibleAndPreload() }
    }

    public func setFitMode(_ mode: FitMode) {
        fitMode = mode
        saveCurrentPref()
        if mode == .smart && viewMode == .page {
            applySmartFitNow(center: true)
        } else {
            smartWindow.restoreIfNeeded(window: hostWindow)
        }
    }

    public func applySmartFitNow(center: Bool = true) {
        guard viewMode == .page, let content = currentContentSize else { return }
        smartWindow.applySmartFit(window: hostWindow, content: content, center: center)
    }

    public func setZoom(_ scale: CGFloat) {
        zoomScale = min(3.0, max(1.0, scale))
        if zoomScale > 1.25 && viewMode == .page {
            Task {
                await decodePages(visibleIndexes)
                if aiEnhanceOn {
                    await decodeEnhancedPages(visibleIndexes)
                }
            }
        }
    }

    public func resetZoom() {
        zoomScale = 1.0
    }

    public func toggleChrome() {
        isChromeHidden.toggle()
    }

    // MARK: - Webtoon Virtual Window Callbacks

    public func webtoonItemAppeared(_ index: Int) {
        guard viewMode == .webtoon else { return }
        webtoonVisibleIndexes.insert(index)
        if let minVis = webtoonVisibleIndexes.min(), minVis != pageIndex {
            pageIndex = minVis
            saveCurrentPref()
            scheduleTouchLibrary()
        }
        let window = WebtoonStripMath.expandStripPrefetch(
            indexes: webtoonVisibleIndexes.sorted(),
            pageCount: totalPages,
            extra: 2
        )
        Task { [weak self] in
            guard let self else { return }
            await self.ensurePagesLoaded(window)
            self.evictDistantImages(center: self.pageIndex, radius: 2)
            if self.aiEnhanceOn {
                self.scheduleAiSync()
            }
        }
    }

    public func webtoonItemDisappeared(_ index: Int) {
        guard viewMode == .webtoon else { return }
        webtoonVisibleIndexes.remove(index)
        if let minVis = webtoonVisibleIndexes.min(), minVis != pageIndex {
            pageIndex = minVis
        }
    }

    // MARK: - Core ML Reader AI Pipeline

    private func handleAiToggleChanged() {
        guard !sourcePath.isEmpty else { return }
        if aiEnhanceOn {
            Task { [weak self] in
                guard let self else { return }
                try? await self.client.preheatReaderEngine(options: self.currentEnhanceOptions())
            }
            generateInstantPreviews(for: visibleIndexes)
            scheduleAiSync()
        } else {
            aiSyncTask?.cancel()
            aiSyncTask = nil
            inFlightAiPages.removeAll()
            inFlightAiSignature = ""
            needsAiResyncAfterInFlight = false
            aiGeneration &+= 1
            isEnhancing = false
            enhanceMessage = nil
            Task { try? await client.cancelReaderEnhance() }
        }
    }

    private func handleAiSettingsChanged() {
        enhancedFiles.removeAll()
        enhancedImages.removeAll()
        instantPreviewImages.removeAll()
        decodedEnhancedMaxPx.removeAll()
        inFlightAiPages.removeAll()
        inFlightAiSignature = ""
        needsAiResyncAfterInFlight = false
        guard aiEnhanceOn, !sourcePath.isEmpty else { return }
        scheduleAiSync()
    }

    private func currentAiSignature(_ opts: EnhanceOptionsDto) -> String {
        "\(sourcePath)|\(opts.engine ?? "")|\(opts.scale ?? 0)|\(opts.noiseLevel ?? 0)|\(opts.tta ?? false)"
    }

    public func scheduleAiSync() {
        guard aiEnhanceOn, !sourcePath.isEmpty else { return }
        let vis = visibleIndexes
        let total = totalPages
        let src = sourcePath
        let jid = jobId
        let opts = currentEnhanceOptions()
        let sig = currentAiSignature(opts)

        let prefetch = ReaderAiPrefetchPlanner.prefetchIndexes(
            visible: vis,
            pageIndex: pageIndex,
            viewMode: viewMode,
            spread: spread,
            totalPages: total,
            coverOffset: coverOffset
        )
        let targetIndexes = vis + prefetch
        let uncachedVisNow = vis.filter { enhancedFiles[$0] == nil }

        // If the backend is already enhancing the exact page(s) the user just turned to,
        // do NOT cancel and restart — let the in-flight inference finish and re-sync after.
        if !inFlightAiPages.isEmpty,
           !ReaderAiPrefetchPlanner.shouldCancelInFlight(
               uncachedVisible: uncachedVisNow,
               inFlightPages: inFlightAiPages,
               currentSignature: sig,
               inFlightSignature: inFlightAiSignature
           ) {
            needsAiResyncAfterInFlight = true
            return
        }

        aiSyncTask?.cancel()
        aiGeneration &+= 1
        let gen = aiGeneration
        needsAiResyncAfterInFlight = false
        let missingLookup = targetIndexes.filter { enhancedFiles[$0] == nil }.map { UInt32($0) }

        aiSyncTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.aiGeneration == gen {
                    self.inFlightAiPages.removeAll()
                    self.inFlightAiSignature = ""
                    self.isEnhancing = false
                    if self.needsAiResyncAfterInFlight {
                        self.needsAiResyncAfterInFlight = false
                        self.scheduleAiSync()
                    }
                }
            }
            guard !Task.isCancelled, self.aiGeneration == gen, self.aiEnhanceOn else { return }

            if !missingLookup.isEmpty {
                if let cached = try? await self.client.lookupReaderEnhancePages(
                    source: src,
                    jobId: jid,
                    pageIndexes: missingLookup,
                    options: opts
                ) {
                    guard !Task.isCancelled, self.aiGeneration == gen else { return }
                    for file in cached {
                        self.enhancedFiles[Int(file.index)] = file
                    }
                    await self.decodeEnhancedPages(cached.map { Int($0.index) })
                }
            }

            let uncachedVisible = vis.filter { self.enhancedFiles[$0] == nil }.map { UInt32($0) }
            let uncachedNext = prefetch.filter { self.enhancedFiles[$0] == nil }.map { UInt32($0) }

            let toEnhance = uncachedVisible + uncachedNext
            guard !toEnhance.isEmpty else {
                self.isEnhancing = false
                self.enhanceMessage = "当前页已增强"
                return
            }

            if ReaderAiPrefetchPlanner.shouldCancelInFlight(
                uncachedVisible: uncachedVisible.map(Int.init),
                inFlightPages: self.inFlightAiPages,
                currentSignature: sig,
                inFlightSignature: self.inFlightAiSignature
            ) {
                try? await self.client.cancelReaderEnhance()
                guard !Task.isCancelled, self.aiGeneration == gen, self.aiEnhanceOn else { return }
            }

            self.isEnhancing = true
            self.generateInstantPreviews(for: vis)
            self.enhanceMessage = self.isShowingInstantPreviewForVisible
                ? "实时超清预览 · AI 精修中..."
                : "正在增强 \(toEnhance.count) 页..."
            do {
                // Enhance visible pages one-by-one when >1 so the first page appears immediately;
                // prefetch remains batched to overlap Decode || CoreML || Encode.
                if !uncachedVisible.isEmpty {
                    self.inFlightAiSignature = sig
                    self.inFlightAiPages = Set(uncachedVisible.map(Int.init))
                    if uncachedVisible.count == 1 {
                        let res = try await self.client.enhanceReaderPages(
                            source: src,
                            jobId: jid,
                            pageIndexes: uncachedVisible,
                            options: opts
                        )
                        guard !Task.isCancelled, self.aiGeneration == gen else { return }
                        for file in res {
                            self.enhancedFiles[Int(file.index)] = file
                        }
                        await self.decodeEnhancedPages(res.map { Int($0.index) })
                    } else {
                        for pageIdx in uncachedVisible {
                            guard !Task.isCancelled, self.aiGeneration == gen else { return }
                            let res = try await self.client.enhanceReaderPages(
                                source: src,
                                jobId: jid,
                                pageIndexes: [pageIdx],
                                options: opts
                            )
                            guard !Task.isCancelled, self.aiGeneration == gen else { return }
                            for file in res {
                                self.enhancedFiles[Int(file.index)] = file
                            }
                            await self.decodeEnhancedPages(res.map { Int($0.index) })
                        }
                    }
                }
                if !uncachedNext.isEmpty && !Task.isCancelled && self.aiGeneration == gen {
                    self.inFlightAiSignature = sig
                    self.inFlightAiPages = Set(uncachedNext.map(Int.init))
                    let res = try await self.client.enhanceReaderPages(
                        source: src,
                        jobId: jid,
                        pageIndexes: uncachedNext,
                        options: opts
                    )
                    guard !Task.isCancelled, self.aiGeneration == gen else { return }
                    for file in res {
                        self.enhancedFiles[Int(file.index)] = file
                    }
                    await self.decodeEnhancedPages(res.map { Int($0.index) })
                }
                self.enhanceMessage = "当前页已增强"
            } catch {
                if !Task.isCancelled && self.aiGeneration == gen {
                    self.enhanceMessage = error.localizedDescription
                }
            }
        }
    }

    public func cancelEnhance() async {
        aiSyncTask?.cancel()
        aiGeneration &+= 1
        isEnhancing = false
        do {
            try await client.cancelReaderEnhance()
            enhanceMessage = "已取消增强"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func refreshEnhanceCacheStats() async {
        enhanceCacheStats = try? await client.readerEnhanceCacheStats()
    }

    public func clearEnhanceCache() async {
        do {
            let res = try await client.clearReaderEnhanceCache()
            enhancedFiles.removeAll()
            enhancedImages.removeAll()
            instantPreviewImages.removeAll()
            decodedEnhancedMaxPx.removeAll()
            await refreshEnhanceCacheStats()
            let fmt = ByteCountFormatter.string(fromByteCount: Int64(res.bytesFreed), countStyle: .file)
            enhanceMessage = "已清理 \(res.removed) 项 (\(fmt))"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func closeReader() async {
        preloadTask?.cancel()
        aiSyncTask?.cancel()
        touchTask?.cancel()
        thumbnailBatchTask?.cancel()
        thumbnailBatchTask = nil
        pendingThumbnailIndexes.removeAll()
        if isEnhancing {
            try? await client.cancelReaderEnhance()
        }
        smartWindow.restoreIfNeeded(window: hostWindow)
        saveCurrentPref()
        if shouldTouchLibrary && !sourcePath.isEmpty {
            try? await client.touchLibrary(path: sourcePath, page: UInt32(max(0, pageIndex)))
        }
        originalFiles.removeAll()
        originalImages.removeAll()
        enhancedFiles.removeAll()
        enhancedImages.removeAll()
        instantPreviewImages.removeAll()
        lastValidPageImages.removeAll()
        thumbnailImages.removeAll()
        pixelSizes.removeAll()
        decodedOriginalMaxPx.removeAll()
        decodedEnhancedMaxPx.removeAll()
        webtoonVisibleIndexes.removeAll()
        inFlightAiPages.removeAll()
        inFlightAiSignature = ""
        needsAiResyncAfterInFlight = false
        try? await client.unloadReaderModels()
        await onBackToLibrary?()
    }

    public func clearThumbnails() {
        thumbnailBatchTask?.cancel()
        thumbnailBatchTask = nil
        pendingThumbnailIndexes.removeAll()
        thumbnailImages.removeAll()
    }

    // MARK: - Loading & Memory Hygiene

    private func loadVisibleAndPreload() async {
        let visible = visibleIndexes
        guard !visible.isEmpty else { return }

        await ensurePagesLoaded(visible)
        evictDistantImages(center: pageIndex, radius: 1)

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

    private func ensurePagesLoaded(_ indexes: [Int]) async {
        let missing = indexes.filter { originalFiles[$0] == nil }.map { UInt32($0) }
        if !missing.isEmpty {
            do {
                let files = try await client.prepareReaderPages(
                    source: sourcePath,
                    jobId: jobId,
                    pageIndexes: missing,
                    preferOriginal: false
                )
                for file in files {
                    originalFiles[Int(file.index)] = file
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        await decodePages(indexes)
    }

    private func decodePages(_ indexes: [Int]) async {
        let maxPx = ReaderCanvasMath.targetDecodeMaxPixel(
            viewportMaxPixel: viewportMaxPixel,
            zoomScale: zoomScale,
            isEnhanced: false
        )
        var work: [(Int, String, Bool)] = []
        for idx in indexes {
            guard let file = originalFiles[idx] else { continue }
            let needsSize = (pixelSizes[idx] == nil)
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
                            let cg = ImageIODecoder.decodeThumbnailCGImage(url: url, maxPixelSize: maxPx)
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
                            let cg = ImageIODecoder.decodeThumbnailCGImage(url: url, maxPixelSize: maxPx)
                            return (item.0, size, cg)
                        }
                    }
                }
                return collected
            }
            for (idx, size, cg) in results {
                if let size, pixelSizes[idx] == nil {
                    pixelSizes[idx] = size
                }
                if let cg {
                    originalImages[idx] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    decodedOriginalMaxPx[idx] = maxPx
                }
            }
        }
        let vis = visibleImages
        if !vis.isEmpty {
            lastValidPageImages = vis
        }
        if aiEnhanceOn {
            generateInstantPreviews(for: visibleIndexes)
        }
    }

    private func generateInstantPreviews(for indexes: [Int]) {
        guard aiEnhanceOn, MetalInstantEnhancer.shared.isAvailable else { return }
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
            guard let self, self.aiEnhanceOn else { return }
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
                let vis = self.visibleImages
                if !vis.isEmpty {
                    self.lastValidPageImages = vis
                }
                if self.isEnhancing && self.isShowingInstantPreviewForVisible {
                    self.enhanceMessage = "实时超清预览 · AI 精修中..."
                }
            }
        }
    }

    private func decodeEnhancedPages(_ indexes: [Int]) async {
        let maxPx = ReaderCanvasMath.targetDecodeMaxPixel(
            viewportMaxPixel: viewportMaxPixel,
            zoomScale: zoomScale,
            isEnhanced: true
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
                            let cg = ImageIODecoder.decodeThumbnailCGImage(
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
                            let cg = ImageIODecoder.decodeThumbnailCGImage(
                                url: URL(fileURLWithPath: item.1),
                                maxPixelSize: maxPx
                            )
                            return (item.0, cg)
                        }
                    }
                }
                return collected
            }
            for (idx, cg) in results {
                if let cg {
                    enhancedImages[idx] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    decodedEnhancedMaxPx[idx] = maxPx
                    instantPreviewImages.removeValue(forKey: idx)
                }
            }
        }
        let vis = visibleImages
        if !vis.isEmpty {
            lastValidPageImages = vis
        }
    }

    private func evictDistantImages(center: Int, radius: Int) {
        let visSet = Set(visibleIndexes)
        originalImages = originalImages.filter { abs($0.key - center) <= radius }
        enhancedImages = enhancedImages.filter { abs($0.key - center) <= radius }
        instantPreviewImages = instantPreviewImages.filter { visSet.contains($0.key) }
        decodedOriginalMaxPx = decodedOriginalMaxPx.filter { abs($0.key - center) <= radius }
        decodedEnhancedMaxPx = decodedEnhancedMaxPx.filter { abs($0.key - center) <= radius }

        // Avoid holding two 4K bitmaps for off-screen pages when AI enhanced bitmap is already cached
        if aiEnhanceOn && !showOriginalComparison {
            for idx in Array(originalImages.keys) where !visSet.contains(idx) && enhancedImages[idx] != nil {
                originalImages.removeValue(forKey: idx)
                decodedOriginalMaxPx.removeValue(forKey: idx)
            }
        }
    }

    // MARK: - Thumbnail Drawer Batch Loader

    public func requestThumbnail(for index: Int) {
        guard index >= 0, index < totalPages, thumbnailImages[index] == nil else { return }
        pendingThumbnailIndexes.insert(index)
        thumbnailBatchTask?.cancel()

        let src = sourcePath
        let jid = jobId
        let center = pageIndex
        thumbnailBatchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(35))
            guard !Task.isCancelled, let self, !self.pendingThumbnailIndexes.isEmpty else { return }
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
                    for f in files {
                        self.originalFiles[Int(f.index)] = f
                    }
                }
            }
            guard !Task.isCancelled else { return }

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

    private func schedulePreloadAround(visible: [Int]) {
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
        let decodeTargets = ReaderAiPrefetchPlanner.prefetchIndexes(
            visible: visible,
            pageIndex: pageIndex,
            viewMode: viewMode,
            spread: spread,
            totalPages: total,
            coverOffset: coverOffset
        )
        let neighborDecode = decodeTargets.filter { originalImages[$0] == nil }
        guard !neededFiles.isEmpty || !neighborDecode.isEmpty else { return }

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
                    for f in files {
                        self.originalFiles[Int(f.index)] = f
                    }
                }
            }
            guard !Task.isCancelled else { return }
            let toDecode = decodeTargets.filter { self.originalImages[$0] == nil }
            if !toDecode.isEmpty {
                await self.decodePages(toDecode)
            }
        }
    }

    private func saveCurrentPref(persistView: Bool = false) {
        guard !sourcePath.isEmpty else { return }
        let pref = BookReaderPref(
            pageIndex: pageIndex,
            spread: spread,
            direction: direction,
            fit: fitMode,
            view: (persistView || hasExplicitViewPref || viewMode == .webtoon) ? viewMode : nil,
            coverOffset: coverOffset
        )
        ReaderPrefsStore.saveBookPref(pref, source: sourcePath)
    }

    private func scheduleTouchLibrary() {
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

public enum ReaderAiPrefetchPlanner {
    public static func prefetchIndexes(
        visible: [Int],
        pageIndex: Int,
        viewMode: ReaderViewMode,
        spread: SpreadMode,
        totalPages: Int,
        coverOffset: Bool
    ) -> [Int] {
        guard totalPages > 0, let last = visible.last else { return [] }
        if viewMode == .webtoon {
            return last + 1 < totalPages ? [last + 1] : []
        }
        let nextStart = ReaderNavigation.stepIndex(
            index: pageIndex,
            dir: 1,
            spread: spread,
            total: totalPages,
            coverOffset: coverOffset
        )
        guard nextStart != pageIndex, nextStart > last else { return [] }
        let nextSpread = ReaderNavigation.visiblePageIndexes(
            index: nextStart,
            spread: spread,
            total: totalPages,
            coverOffset: coverOffset
        )
        let visSet = Set(visible)
        return nextSpread.filter { !visSet.contains($0) }
    }

    public static func shouldCancelInFlight(
        uncachedVisible: [Int],
        inFlightPages: Set<Int>,
        currentSignature: String,
        inFlightSignature: String
    ) -> Bool {
        guard !inFlightPages.isEmpty else { return false }
        if currentSignature != inFlightSignature {
            return true
        }
        if uncachedVisible.isEmpty {
            return false
        }
        return !Set(uncachedVisible).isSubset(of: inFlightPages)
    }
}
