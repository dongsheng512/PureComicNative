import AppKit
import DaemonClient
import DesignSystem
import Foundation
import Observation

public struct ReaderCollectionContext: Sendable, Equatable {
    public let collectionId: String
    public let collectionTitle: String
    public let volumes: [LibraryEntry]
    public let currentIndex: Int

    public init(
        collectionId: String,
        collectionTitle: String,
        volumes: [LibraryEntry],
        currentIndex: Int
    ) {
        self.collectionId = collectionId
        self.collectionTitle = collectionTitle
        self.volumes = volumes
        self.currentIndex = currentIndex
    }

    public var nextVolume: LibraryEntry? {
        let next = currentIndex + 1
        guard volumes.indices.contains(next) else { return nil }
        return volumes[next]
    }

    public var previousVolume: LibraryEntry? {
        let prev = currentIndex - 1
        guard volumes.indices.contains(prev) else { return nil }
        return volumes[prev]
    }
}

@MainActor
@Observable
public final class ReaderViewModel {
    public let client: any ReaderDaemonServing
    public var onBackToLibrary: (() async -> Void)?
    public var onSwitchVolume: ((LibraryEntry) async -> Void)?
    public var onRecordReadTime: ((_ path: String, _ seconds: UInt64) async -> Void)?

    public var collectionContext: ReaderCollectionContext?
    public var showNextVolumePrompt: Bool = false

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

    public var bookmarks: Set<Int> = []
    public var sortedBookmarks: [Int] { bookmarks.sorted() }

    public var autoCropMargins: Bool {
        didSet {
            guard !isRestoringBookPrefs else { return }
            ReaderPrefsStore.saveAutoCropMargins(autoCropMargins)
            if !sourcePath.isEmpty {
                saveCurrentPref()
                if autoCropMargins {
                    scheduleCropDetection(for: visibleIndexes)
                }
            }
        }
    }
    public var autoDetectWideSpread: Bool {
        didSet {
            guard !isRestoringBookPrefs else { return }
            ReaderPrefsStore.saveAutoDetectWideSpread(autoDetectWideSpread)
            if !sourcePath.isEmpty {
                if viewMode == .page && spread == .double && totalPages > 0 {
                    pageIndex = ReaderNavigation.alignIndex(
                        pageIndex,
                        spread: spread,
                        total: totalPages,
                        coverOffset: coverOffset,
                        widePages: activeWidePages
                    )
                    saveCurrentPref()
                    Task { await loadVisibleAndPreload() }
                } else {
                    saveCurrentPref()
                }
            }
        }
    }

    public var widePages: Set<Int> = []
    public var activeWidePages: Set<Int> {
        autoDetectWideSpread ? widePages : []
    }
    public var cropRects: [Int: CGRect] = [:]
    public var tocItems: [ReaderTocItem] = []

    public var colorFilter: ReaderColorFilter {
        didSet {
            guard colorFilter != oldValue else { return }
            ReaderPrefsStore.saveColorFilter(colorFilter)
            clearFilteredImageCache()
            if !colorFilter.isIdentity && !sourcePath.isEmpty {
                scheduleColorFilter(for: visibleIndexes)
            }
        }
    }
    public var filteredImages: [Int: NSImage] = [:]

    public var hybridBwRouting: Bool {
        didSet {
            guard hybridBwRouting != oldValue else { return }
            ReaderPrefsStore.saveHybridBwRouting(hybridBwRouting)
            handleAiSettingsChanged()
        }
    }

    public var keyPreset: ReaderKeyPreset {
        didSet {
            ReaderPrefsStore.saveKeyPreset(keyPreset)
        }
    }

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
    public var pixelSizes: [Int: CGSize] = [:] {
        didSet {
            recomputeWebtoonMetrics()
        }
    }
    public private(set) var estimatedWebtoonAspect: CGFloat = WebtoonStripMath.defaultAspect
    public private(set) var webtoonNaturalWidth: CGFloat?
    @ObservationIgnored internal var webtoonMetricsRecomputeCount: Int = 0

    // Webtoon virtual strip tracking
    public var webtoonVisibleIndexes: Set<Int> = []
    public var webtoonScrollTarget: Int?

    // Core ML Reader AI Pipeline
    public var engines: [EngineInfo] = []
    public var selectedEngineId: String {
        didSet {
            if !isRestoringBookAiPref {
                ReaderPrefsStore.saveEngineId(selectedEngineId)
            }
            handleAiSettingsChanged()
        }
    }
    public var aiEnhanceOn: Bool {
        didSet {
            ReaderPrefsStore.saveAiEnhanceOn(aiEnhanceOn)
            handleAiToggleChanged()
        }
    }
    public var enhanceScale: Int {
        didSet {
            if !isRestoringBookAiPref {
                ReaderPrefsStore.saveEnhanceScale(enhanceScale)
            }
            handleAiSettingsChanged()
        }
    }
    public var enhanceNoise: Int {
        didSet {
            if !isRestoringBookAiPref {
                ReaderPrefsStore.saveEnhanceNoise(enhanceNoise)
            }
            handleAiSettingsChanged()
        }
    }
    public var detectedContentKind: BookContentKind = .unknown
    public var showOriginalComparison: Bool = false {
        didSet {
            guard showOriginalComparison != oldValue, !sourcePath.isEmpty else { return }
            if showOriginalComparison {
                let missing = visibleIndexes.filter { originalImages[$0] == nil }
                if !missing.isEmpty {
                    Task { @MainActor [weak self] in
                        guard let self, self.showOriginalComparison else { return }
                        await self.ensurePagesLoaded(missing)
                    }
                }
            } else {
                if viewMode == .webtoon {
                    evictWebtoonDistantImages(margin: 2)
                } else {
                    evictDistantImages(center: pageIndex, radius: spread == .double ? 3 : 1)
                }
            }
            if !colorFilter.isIdentity {
                scheduleColorFilter(for: visibleIndexes)
            }
        }
    }
    public var isEnhancing: Bool = false
    public var enhanceMessage: String?
    public var enhanceCacheStats: EnhanceCacheStats?
    public var errorMessage: String?
    public var edgeToast: String?
    public internal(set) var lastValidPageImages: [NSImage] = []
    public internal(set) var lastValidCropRects: [CGRect] = []
    public var thumbnailImages: [Int: NSImage] = [:]
    public var displayStyle: ReaderDisplayStyle {
        didSet { ReaderPrefsStore.saveDisplayStyle(displayStyle) }
    }

    public let smartWindow = SmartWindowController()
    public weak var hostWindow: NSWindow?

    var shouldTouchLibrary = false
    var hasExplicitViewPref = false
    var viewportMaxPixel: CGFloat = 2048
    var decodedOriginalMaxPx: [Int: CGFloat] = [:]
    var decodedEnhancedMaxPx: [Int: CGFloat] = [:]
    var touchTask: Task<Void, Never>?
    var lastNavigationDir: Int = 1
    var lastPageTurnAt: Date?
    var preloadTask: Task<Void, Never>?
    var webtoonLoadTask: Task<Void, Never>?
    var aiSyncTask: Task<Void, Never>?
    var edgeToastTask: Task<Void, Never>?
    var thumbnailBatchTask: Task<Void, Never>?
    var pendingThumbnailIndexes: Set<Int> = []
    var aiGeneration: UInt64 = 0
    var sessionGeneration: UInt64 = 0
    var inFlightAiPages: Set<Int> = []
    var inFlightAiSignature: String = ""
    var needsAiResyncAfterInFlight = false
    var isRestoringBookAiPref = false
    var isRestoringBookPrefs = false
    var isApplyingAiConfig = false
    var bookAiEngineId: String?
    var bookAiScale: Int?
    var bookAiNoise: Int?
    var contentClassifyTask: Task<Void, Never>?
    var classifiedSamplePaths: [String] = []
    var inFlightCropPages: Set<Int> = []
    var colorFilterTask: Task<Void, Never>?
    var colorFilterGeneration: UInt64 = 0
    @ObservationIgnored var filteredImageSourceIds: [Int: ObjectIdentifier] = [:]
    var tocTask: Task<Void, Never>?
    var sessionReadStart: Date?

    public init(client: any ReaderDaemonServing) {
        self.client = client
        self.bgPreset = ReaderPrefsStore.loadBg()
        self.displayStyle = ReaderPrefsStore.loadDisplayStyle()
        self.selectedEngineId = ReaderPrefsStore.loadEngineId()
        self.aiEnhanceOn = ReaderPrefsStore.loadAiEnhanceOn()
        self.enhanceScale = ReaderPrefsStore.loadEnhanceScale()
        self.enhanceNoise = ReaderPrefsStore.loadEnhanceNoise()
        self.webtoonMaxWidth = ReaderPrefsStore.loadWebtoonMaxWidth()
        self.autoCropMargins = ReaderPrefsStore.loadAutoCropMargins()
        self.autoDetectWideSpread = ReaderPrefsStore.loadAutoDetectWideSpread()
        self.colorFilter = ReaderPrefsStore.loadColorFilter()
        self.hybridBwRouting = ReaderPrefsStore.loadHybridBwRouting()
        self.keyPreset = ReaderPrefsStore.loadKeyPreset()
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
            coverOffset: coverOffset,
            widePages: activeWidePages
        )
    }

    public func activeCropRect(for index: Int) -> CGRect {
        guard autoCropMargins, let rect = cropRects[index] else {
            return MarginCropAnalyzer.fullRect
        }
        return MarginCropAnalyzer.clampedNormalizedRect(rect)
    }

    public var visibleImages: [NSImage] {
        visibleIndexes.compactMap { displayImage(for: $0) }
    }

    public var canvasDisplayImages: [NSImage] {
        let current = visibleImages
        return current.isEmpty ? lastValidPageImages : current
    }

    public var canvasCropRects: [CGRect] {
        let current = visibleIndexes.compactMap { idx -> CGRect? in
            guard displayImage(for: idx) != nil else { return nil }
            return activeCropRect(for: idx)
        }
        return current.isEmpty ? lastValidCropRects : current
    }

    func updateLastValidSnapshot() {
        let pairs = visibleIndexes.compactMap { idx -> (NSImage, CGRect)? in
            guard let img = displayImage(for: idx) else { return nil }
            return (img, activeCropRect(for: idx))
        }
        if !pairs.isEmpty {
            lastValidPageImages = pairs.map(\.0)
            lastValidCropRects = pairs.map(\.1)
        }
    }

    public enum EnhanceVisibleState: Equatable, Sendable {
        case none
        case partial(done: Int, total: Int)
        case complete
    }

    public var visibleEnhanceState: EnhanceVisibleState {
        guard aiEnhanceOn, !visibleIndexes.isEmpty else { return .none }
        let done = visibleIndexes.filter { enhancedImages[$0] != nil }.count
        if done == 0 { return .none }
        if done == visibleIndexes.count { return .complete }
        return .partial(done: done, total: visibleIndexes.count)
    }

    public var isShowingEnhanced: Bool {
        visibleEnhanceState == .complete
    }

    public var isShowingAnyEnhanced: Bool {
        visibleEnhanceState != .none
    }

    private func recomputeWebtoonMetrics() {
        webtoonMetricsRecomputeCount += 1
        var aspects: [CGFloat] = []
        var widths: [CGFloat] = []
        var detectedWide: Set<Int> = []
        aspects.reserveCapacity(pixelSizes.count)
        widths.reserveCapacity(pixelSizes.count)
        for (idx, s) in pixelSizes where s.width > 0 && s.height > 0 {
            aspects.append(s.height / s.width)
            widths.append(s.width)
            if (s.width / s.height) > 1.15 {
                detectedWide.insert(idx)
            }
        }
        if widePages != detectedWide {
            widePages = detectedWide
        }
        estimatedWebtoonAspect = WebtoonStripMath.medianSample(aspects) ?? WebtoonStripMath.defaultAspect
        webtoonNaturalWidth = WebtoonStripMath.medianSample(widths)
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

    func rawDisplayImage(for index: Int) -> NSImage? {
        if aiEnhanceOn && !showOriginalComparison {
            if let enh = enhancedImages[index] {
                return enh
            }
            if let instant = instantPreviewImages[index] {
                return instant
            }
            return originalImages[index]
        }
        return originalImages[index] ?? enhancedImages[index] ?? instantPreviewImages[index]
    }

    public func displayImage(for index: Int) -> NSImage? {
        guard let base = rawDisplayImage(for: index) else { return nil }
        if !colorFilter.isIdentity,
           let filtered = filteredImages[index],
           let expectedId = filteredImageSourceIds[index],
           expectedId == imageIdentity(base) {
            return filtered
        }
        return base
    }

    func imageIdentity(_ image: NSImage) -> ObjectIdentifier {
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return ObjectIdentifier(cg)
        }
        return ObjectIdentifier(image)
    }

    func clearFilteredImageCache() {
        colorFilterTask?.cancel()
        colorFilterTask = nil
        colorFilterGeneration &+= 1
        filteredImages.removeAll()
        filteredImageSourceIds.removeAll()
    }

    func scheduleColorFilter(for indexes: [Int]) {
        guard !colorFilter.isIdentity else { return }
        let activeFilter = colorFilter
        let gen = sessionGeneration
        let filterGen = colorFilterGeneration
        let src = sourcePath
        let targets: [(Int, ObjectIdentifier, CGImage)] = indexes.compactMap { idx in
            guard let base = rawDisplayImage(for: idx) else { return nil }
            let srcId = imageIdentity(base)
            if filteredImages[idx] != nil && filteredImageSourceIds[idx] == srcId {
                return nil
            }
            guard let cg = base.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                return nil
            }
            return (idx, srcId, cg)
        }
        guard !targets.isEmpty else { return }

        colorFilterTask?.cancel()
        colorFilterTask = Task { @MainActor [weak self] in
            let results = await withTaskGroup(of: (Int, ObjectIdentifier, CGImage?).self) { group in
                for (idx, srcId, cg) in targets {
                    group.addTask(priority: .userInitiated) {
                        let out = MetalInstantEnhancer.shared.applyColorFilter(cgImage: cg, filter: activeFilter)
                        return (idx, srcId, out)
                    }
                }
                var collected: [(Int, ObjectIdentifier, CGImage?)] = []
                for await pair in group {
                    collected.append(pair)
                }
                return collected
            }
            guard !Task.isCancelled,
                  let self,
                  self.sessionGeneration == gen,
                  self.colorFilterGeneration == filterGen,
                  self.sourcePath == src,
                  self.colorFilter == activeFilter else { return }
            var changed = false
            for (idx, srcId, outCg) in results {
                if let outCg {
                    self.filteredImages[idx] = NSImage(
                        cgImage: outCg,
                        size: NSSize(width: outCg.width, height: outCg.height)
                    )
                    self.filteredImageSourceIds[idx] = srcId
                    changed = true
                }
            }
            if changed {
                self.updateLastValidSnapshot()
            }
        }
    }

    func scheduleCropDetection(for indexes: [Int]) {
        guard autoCropMargins else { return }
        let gen = sessionGeneration
        let src = sourcePath
        let targets: [(Int, CGImage)] = indexes.compactMap { idx in
            guard cropRects[idx] == nil, !inFlightCropPages.contains(idx) else { return nil }
            guard let image = originalImages[idx] ?? enhancedImages[idx],
                  let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                return nil
            }
            return (idx, cg)
        }
        guard !targets.isEmpty else { return }
        for (idx, _) in targets {
            inFlightCropPages.insert(idx)
        }

        Task { @MainActor [weak self] in
            let results = await withTaskGroup(of: (Int, CGRect).self) { group in
                for (idx, cg) in targets {
                    group.addTask(priority: .utility) {
                        (idx, MarginCropAnalyzer.detectContentRect(in: cg))
                    }
                }
                var collected: [(Int, CGRect)] = []
                for await item in group {
                    collected.append(item)
                }
                return collected
            }
            guard let self, self.sessionGeneration == gen, self.sourcePath == src else { return }
            var updated = false
            for (idx, rect) in results {
                self.inFlightCropPages.remove(idx)
                self.cropRects[idx] = rect
                updated = true
            }
            if updated {
                self.updateLastValidSnapshot()
            }
        }
    }

    func flushReadTime() {
        guard let start = sessionReadStart, !sourcePath.isEmpty else {
            sessionReadStart = nil
            return
        }
        let elapsed = Date().timeIntervalSince(start)
        sessionReadStart = nil
        guard elapsed >= 5.0 else { return }
        let seconds = UInt64(elapsed.rounded(.down))
        guard seconds >= 5, let recorder = onRecordReadTime else { return }
        let path = sourcePath
        Task {
            await recorder(path, seconds)
        }
    }

    public var engineProfiles: [EngineProfile] {
        EngineCatalog.profiles(from: engines)
    }

    public var selectedProfile: EngineProfile {
        EngineCatalog.profile(id: selectedEngineId, in: engines)
    }

    public func open(
        entry: LibraryEntry?,
        sourcePath: String,
        title: String,
        jobId: String?,
        collectionContext: ReaderCollectionContext? = nil
    ) async {
        flushReadTime()
        sessionGeneration &+= 1
        let sessionGen = sessionGeneration
        aiGeneration &+= 1
        preloadTask?.cancel()
        preloadTask = nil
        webtoonLoadTask?.cancel()
        webtoonLoadTask = nil
        aiSyncTask?.cancel()
        aiSyncTask = nil
        touchTask?.cancel()
        touchTask = nil
        thumbnailBatchTask?.cancel()
        thumbnailBatchTask = nil
        pendingThumbnailIndexes.removeAll()
        contentClassifyTask?.cancel()
        contentClassifyTask = nil
        classifiedSamplePaths.removeAll()
        tocTask?.cancel()
        tocTask = nil
        tocItems.removeAll()
        clearFilteredImageCache()
        cropRects.removeAll()
        inFlightCropPages.removeAll()
        widePages.removeAll()
        lastValidCropRects.removeAll()
        self.detectedContentKind = .unknown
        inFlightAiPages.removeAll()
        inFlightAiSignature = ""
        needsAiResyncAfterInFlight = false

        self.sourcePath = sourcePath
        self.sessionReadStart = Date()
        self.bookTitle = title
        self.jobId = jobId
        self.shouldTouchLibrary = (entry != nil)
        self.collectionContext = collectionContext
        self.showNextVolumePrompt = false

        let savedPref = ReaderPrefsStore.loadBookPref(source: sourcePath)
        self.isRestoringBookPrefs = true
        self.spread = savedPref.spread
        self.direction = savedPref.direction
        self.fitMode = savedPref.fit
        self.coverOffset = savedPref.coverOffset
        self.hasExplicitViewPref = (savedPref.view != nil)
        self.viewMode = savedPref.view ?? .page
        self.bookmarks = Set(savedPref.bookmarks.filter { $0 >= 0 })
        self.autoCropMargins = savedPref.autoCropMargins ?? ReaderPrefsStore.loadAutoCropMargins()
        self.autoDetectWideSpread = savedPref.autoDetectWideSpread ?? ReaderPrefsStore.loadAutoDetectWideSpread()
        self.isRestoringBookPrefs = false
        self.zoomScale = 1.0
        self.isChromeHidden = false
        self.showOriginalComparison = false
        self.bookAiEngineId = savedPref.aiEngineId.map { EngineCatalog.normalizeEngineId($0) }
        self.bookAiScale = savedPref.aiScale
        self.bookAiNoise = savedPref.aiNoise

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
            guard sessionGeneration == sessionGen else { return }
        }
        restoreBookOrGlobalAiPref(from: savedPref)

        do {
            let state = try await client.getReaderState(source: sourcePath, jobId: jobId)
            guard sessionGeneration == sessionGen else { return }
            self.readerState = state

            let tocSource = sourcePath
            let tocPages = state.pages
            tocTask?.cancel()
            tocTask = Task { @MainActor [weak self] in
                let items = await Task.detached(priority: .utility) {
                    ReaderTocBuilder.build(sourcePath: tocSource, pages: tocPages)
                }.value
                guard !Task.isCancelled,
                      let self,
                      self.sessionGeneration == sessionGen,
                      self.sourcePath == tocSource else { return }
                self.tocItems = items
            }

            if !hasExplicitViewPref && WebtoonDetect.shouldDefaultWebtoon(pageNames: state.pages.map(\.name)) {
                self.viewMode = .webtoon
            }

            let activeSpread: SpreadMode = self.viewMode == .webtoon ? .single : self.spread
            self.pageIndex = ReaderNavigation.alignIndex(
                initialPage,
                spread: activeSpread,
                total: Int(state.pageCount),
                coverOffset: self.coverOffset,
                widePages: self.activeWidePages
            )

            if self.viewMode == .webtoon && self.pageIndex > 0 {
                self.webtoonScrollTarget = self.pageIndex
            }

            if self.aiEnhanceOn {
                Task { [weak self] in
                    guard let self, self.sessionGeneration == sessionGen else { return }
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
                guard sessionGeneration == sessionGen else { return }
                if self.aiEnhanceOn {
                    scheduleAiSync()
                }
            }
        } catch {
            guard sessionGeneration == sessionGen else { return }
            self.errorMessage = error.localizedDescription
        }
    }

    // MARK: - Navigation & Settings

    public func setReadingMode(_ choice: ReadingModeChoice) {
        let target = ReaderNavigation.readingModeTarget(
            choice: choice,
            currentIndex: pageIndex,
            total: totalPages,
            coverOffset: coverOffset,
            widePages: activeWidePages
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
        webtoonLoadTask?.cancel()
        webtoonLoadTask = nil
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
            coverOffset: coverOffset,
            widePages: activeWidePages
        )
        if viewMode == .webtoon {
            pageIndex = aligned
            webtoonScrollTarget = aligned
            saveCurrentPref()
            scheduleTouchLibrary()
            return
        }
        guard aligned != pageIndex || visibleImages.isEmpty else { return }
        if aligned != pageIndex {
            showNextVolumePrompt = false
            lastNavigationDir = aligned < pageIndex ? -1 : 1
            lastPageTurnAt = Date()
        }
        pageIndex = aligned
        zoomScale = 1.0
        saveCurrentPref()
        scheduleTouchLibrary()
        Task { await loadVisibleAndPreload() }
    }

    public func step(_ dir: Int) {
        lastNavigationDir = dir < 0 ? -1 : 1
        let activeSpread: SpreadMode = viewMode == .webtoon ? .single : spread
        let next = ReaderNavigation.stepIndex(
            index: pageIndex,
            dir: dir,
            spread: activeSpread,
            total: totalPages,
            coverOffset: coverOffset,
            widePages: activeWidePages
        )
        if next != pageIndex {
            showNextVolumePrompt = false
            goToPage(next)
        } else if totalPages > 0 {
            if dir > 0, let nextVol = collectionContext?.nextVolume {
                if showNextVolumePrompt {
                    Task { [weak self] in
                        await self?.switchToVolume(nextVol)
                    }
                } else {
                    showNextVolumePrompt = true
                }
            } else {
                if dir < 0 {
                    showNextVolumePrompt = false
                }
                showEdgeToast(dir < 0 ? "已是第一页" : "已是最后一页")
            }
        }
    }

    public func switchToVolume(_ entry: LibraryEntry) async {
        showNextVolumePrompt = false
        flushReadTime()
        saveCurrentPref()
        if let onSwitchVolume {
            await onSwitchVolume(entry)
        }
    }

    public func dismissNextVolumePrompt() {
        showNextVolumePrompt = false
    }

    public func isBookmarked(_ page: Int) -> Bool {
        bookmarks.contains(page)
    }

    public func toggleBookmark(page: Int? = nil) {
        let target = page ?? pageIndex
        guard target >= 0 else { return }
        if bookmarks.contains(target) {
            bookmarks.remove(target)
            showEdgeToast("已移除书签 · 第 \(target + 1) 页")
        } else {
            bookmarks.insert(target)
            showEdgeToast("已添加书签 · 第 \(target + 1) 页")
        }
        saveCurrentPref()
    }

    public func exportCurrentPage() {
        PageExporter.exportCurrentPage(from: self)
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
            coverOffset: enabled,
            widePages: activeWidePages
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
        webtoonLoadTask?.cancel()
        let gen = sessionGeneration
        webtoonLoadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(45))
            guard !Task.isCancelled, let self, self.sessionGeneration == gen, self.viewMode == .webtoon else { return }
            let visibleSnapshot = self.webtoonVisibleIndexes.sorted()
            let window = WebtoonStripMath.expandStripPrefetch(
                indexes: visibleSnapshot,
                pageCount: self.totalPages,
                extra: 2
            )
            await self.ensurePagesLoaded(window)
            guard !Task.isCancelled, self.sessionGeneration == gen, self.viewMode == .webtoon else { return }
            self.evictWebtoonDistantImages(margin: 2)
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

    public func closeReader() async {
        flushReadTime()
        sessionGeneration &+= 1
        aiGeneration &+= 1
        preloadTask?.cancel()
        preloadTask = nil
        webtoonLoadTask?.cancel()
        webtoonLoadTask = nil
        aiSyncTask?.cancel()
        touchTask?.cancel()
        thumbnailBatchTask?.cancel()
        thumbnailBatchTask = nil
        pendingThumbnailIndexes.removeAll()
        contentClassifyTask?.cancel()
        contentClassifyTask = nil
        classifiedSamplePaths.removeAll()
        tocTask?.cancel()
        tocTask = nil
        tocItems.removeAll()
        clearFilteredImageCache()
        cropRects.removeAll()
        inFlightCropPages.removeAll()
        widePages.removeAll()
        detectedContentKind = .unknown
        let closingSource = sourcePath
        let closingPage = UInt32(max(0, pageIndex))
        let touchNeeded = shouldTouchLibrary && !closingSource.isEmpty
        let wasEnhancing = isEnhancing
        showNextVolumePrompt = false
        collectionContext = nil
        saveCurrentPref()

        // Start route fade + window resize immediately on the first frame;
        // if no coordinator handler is attached (e.g. unit test), restore directly.
        if onBackToLibrary == nil {
            smartWindow.restoreIfNeeded(window: hostWindow)
        }
        await onBackToLibrary?()

        originalFiles.removeAll()
        originalImages.removeAll()
        enhancedFiles.removeAll()
        enhancedImages.removeAll()
        instantPreviewImages.removeAll()
        lastValidPageImages.removeAll()
        lastValidCropRects.removeAll()
        thumbnailImages.removeAll()
        pixelSizes.removeAll()
        decodedOriginalMaxPx.removeAll()
        decodedEnhancedMaxPx.removeAll()
        webtoonVisibleIndexes.removeAll()
        inFlightAiPages.removeAll()
        inFlightAiSignature = ""
        needsAiResyncAfterInFlight = false
        MemoryPressureHelper.reclaimMallocPages()

        let client = self.client
        Task {
            if wasEnhancing {
                try? await client.cancelReaderEnhance()
            }
            if touchNeeded {
                try? await client.touchLibrary(path: closingSource, page: closingPage)
            }
            try? await client.unloadReaderModels()
        }
    }

}
