import AppKit
@testable import DaemonClient
import Foundation
@testable import Reader
import Testing

private actor FakeReaderDaemon: ReaderDaemonServing {
    let tempDir: URL
    let pageCount: Int
    var prepareCalls: [[UInt32]] = []
    var prepareCallsBySource: [(String?, [UInt32])] = []
    var lookupCalls: [[UInt32]] = []
    var enhanceCalls: [[UInt32]] = []
    var preheatCalls: [EnhanceOptionsDto?] = []
    var cancelCount = 0
    var unloadCount = 0
    var touchCalls: [(String, UInt32?)] = []
    var delayBySourceNs: [String: UInt64] = [:]
    var customEngines: [EngineInfo]?

    init(pageCount: Int = 10, delayBySourceNs: [String: UInt64] = [:], customEngines: [EngineInfo]? = nil) throws {
        self.pageCount = pageCount
        self.delayBySourceNs = delayBySourceNs
        self.customEngines = customEngines
        self.tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("purecomic-reader-vm-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        for i in 0..<pageCount {
            try Self.writeTinyPng(to: tempDir.appendingPathComponent(String(format: "orig_%04d.png", i)))
            try Self.writeTinyPng(to: tempDir.appendingPathComponent(String(format: "enh_%04d.png", i)))
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private static func writeTinyPng(to url: URL) throws {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 32,
            pixelsHigh: 48,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 32, height: 48).fill()
        NSGraphicsContext.restoreGraphicsState()
        let data = rep.representation(using: .png, properties: [:])!
        try data.write(to: url)
    }

    func listEngines() async throws -> [EngineInfo] {
        if let customEngines { return customEngines }
        return [
            EngineInfo(
                id: "apisr-coreml",
                label: "APISR Core ML",
                available: true,
                detail: "test",
                scales: [2, 4],
                models: []
            )
        ]
    }

    func touchLibrary(path: String, page: UInt32?) async throws {
        touchCalls.append((path, page))
    }

    func getReaderState(source: String?, jobId: String?) async throws -> ReaderState {
        let pages = (0..<pageCount).map { idx in
            ReaderPageMeta(index: UInt32(idx), name: String(format: "%03d.png", idx + 1), status: "pending", kind: "original")
        }
        return ReaderState(
            jobId: jobId,
            source: source ?? "/tmp/fake.cbz",
            title: "Fake Book",
            pageCount: UInt32(pageCount),
            jobState: nil,
            pagesDone: 0,
            pages: pages
        )
    }

    func prepareReaderPages(
        source: String?,
        jobId: String?,
        pageIndexes: [UInt32],
        preferOriginal: Bool
    ) async throws -> [ReaderPageFile] {
        prepareCalls.append(pageIndexes)
        prepareCallsBySource.append((source, pageIndexes))
        if let src = source, let delay = delayBySourceNs[src], delay > 0 {
            try? await Task.sleep(nanoseconds: delay)
        }
        let prefix = source.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent + "_" } ?? ""
        return pageIndexes.map { idx in
            ReaderPageFile(
                index: idx,
                name: String(format: "%@%03d.png", prefix, idx + 1),
                kind: "original",
                path: tempDir.appendingPathComponent(String(format: "orig_%04d.png", idx)).path
            )
        }
    }

    func enhanceReaderPages(
        source: String?,
        jobId: String?,
        pageIndexes: [UInt32],
        options: EnhanceOptionsDto?
    ) async throws -> [ReaderPageFile] {
        enhanceCalls.append(pageIndexes)
        return pageIndexes.map { idx in
            ReaderPageFile(
                index: idx,
                name: String(format: "%03d.png", idx + 1),
                kind: "enhanced",
                path: tempDir.appendingPathComponent(String(format: "enh_%04d.png", idx)).path
            )
        }
    }

    func lookupReaderEnhancePages(
        source: String?,
        jobId: String?,
        pageIndexes: [UInt32],
        options: EnhanceOptionsDto?
    ) async throws -> [ReaderPageFile] {
        lookupCalls.append(pageIndexes)
        return []
    }

    func cancelReaderEnhance() async throws {
        cancelCount += 1
    }

    func preheatReaderEngine(options: EnhanceOptionsDto?) async throws {
        preheatCalls.append(options)
    }

    func unloadReaderModels() async throws {
        unloadCount += 1
    }

    func readerEnhanceCacheStats() async throws -> EnhanceCacheStats {
        EnhanceCacheStats(bytes: 1024, files: 2, maxBytes: 1024 * 1024, maxFiles: 400)
    }

    func clearReaderEnhanceCache() async throws -> EnhanceCacheClearResult {
        EnhanceCacheClearResult(removed: 2, bytesFreed: 1024)
    }
}

@Suite("ReaderViewModel Tests", .serialized)
@MainActor
struct ReaderViewModelTests {
    private func waitUntil(
        timeout: Duration = .seconds(3),
        interval: Duration = .milliseconds(25),
        _ condition: @escaping @MainActor () async -> Bool
    ) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if await condition() {
                return true
            }
            try await Task.sleep(for: interval)
        }
        return await condition()
    }

    @Test("Page navigation evicts distant originalImages outside radius 1")
    func pageNavigationEvictsDistantImages() async throws {
        let fake = try FakeReaderDaemon(pageCount: 10)
        let vm = ReaderViewModel(client: fake)
        vm.aiEnhanceOn = false
        let uniqueSource = "/tmp/fake-evict-\(UUID().uuidString).cbz"

        await vm.open(entry: nil, sourcePath: uniqueSource, title: "Evict Book", jobId: nil)
        #expect(vm.originalImages[0] != nil)

        vm.goToPage(5)
        let ready = try await waitUntil {
            vm.originalImages[5] != nil && vm.originalImages[0] == nil
        }

        #expect(ready)
        #expect(vm.originalImages[5] != nil)
        #expect(vm.originalImages[0] == nil)
    }

    @Test("AI enhance sync populates enhancedImages and cancel resets state")
    func aiEnhanceAndCancel() async throws {
        let fake = try FakeReaderDaemon(pageCount: 6)
        let vm = ReaderViewModel(client: fake)
        vm.aiEnhanceOn = false
        let uniqueSource = "/tmp/fake-ai-\(UUID().uuidString).cbz"

        await vm.open(entry: nil, sourcePath: uniqueSource, title: "AI Book", jobId: nil)
        vm.toggleAiQuick()
        let ready = try await waitUntil {
            let callsEmpty = await fake.enhanceCalls.isEmpty
            return vm.enhancedImages[0] != nil && !callsEmpty
        }

        #expect(ready)
        #expect(vm.aiEnhanceOn == true)
        #expect(vm.enhancedImages[0] != nil)
        #expect(await !fake.enhanceCalls.isEmpty)

        await vm.cancelEnhance()
        #expect(vm.isEnhancing == false)
        #expect(await fake.cancelCount >= 1)
    }

    @Test("closeReader clears caches, unloads models, and invokes onBackToLibrary")
    func closeReaderHygiene() async throws {
        let fake = try FakeReaderDaemon(pageCount: 4)
        let vm = ReaderViewModel(client: fake)
        vm.aiEnhanceOn = false
        let uniqueSource = "/tmp/fake-close-\(UUID().uuidString).cbz"
        var backCalled = false
        vm.onBackToLibrary = {
            backCalled = true
        }

        await vm.open(entry: nil, sourcePath: uniqueSource, title: "Close Book", jobId: nil)
        #expect(!vm.originalImages.isEmpty)

        await vm.closeReader()

        #expect(vm.originalFiles.isEmpty)
        #expect(vm.originalImages.isEmpty)
        #expect(vm.enhancedFiles.isEmpty)
        #expect(vm.enhancedImages.isEmpty)
        #expect(vm.instantPreviewImages.isEmpty)
        #expect(vm.thumbnailImages.isEmpty)
        #expect(vm.lastValidPageImages.isEmpty)
        #expect(backCalled == true)

        let unloaded = try await waitUntil {
            await fake.unloadCount == 1
        }
        #expect(unloaded)
    }

    @Test("visibleEnhanceState distinguishes none, partial, and complete in double-page spread")
    func doublePagePartialEnhanceState() async throws {
        let fake = try FakeReaderDaemon(pageCount: 6)
        let vm = ReaderViewModel(client: fake)
        vm.aiEnhanceOn = false
        await vm.open(entry: nil, sourcePath: "/tmp/fake-partial-\(UUID().uuidString).cbz", title: "Spread", jobId: nil)
        vm.viewMode = .page
        vm.spread = .double
        vm.coverOffset = false
        vm.pageIndex = 0
        #expect(vm.visibleIndexes == [0, 1])

        vm.aiEnhanceOn = true
        let img = NSImage(size: NSSize(width: 10, height: 10))
        vm.enhancedImages = [0: img]
        #expect(vm.visibleEnhanceState == .partial(done: 1, total: 2))
        #expect(vm.isShowingEnhanced == false)
        #expect(vm.isShowingAnyEnhanced == true)

        vm.enhancedImages[1] = img
        #expect(vm.visibleEnhanceState == .complete)
        #expect(vm.isShowingEnhanced == true)
        #expect(vm.isShowingAnyEnhanced == true)

        vm.enhancedImages.removeAll()
        #expect(vm.visibleEnhanceState == .none)
        #expect(vm.isShowingAnyEnhanced == false)
    }

    @Test("evictWebtoonDistantImages retains visible range plus margin 4 and caches pixel metrics")
    func webtoonEvictionAndMetricsCaching() async throws {
        let fake = try FakeReaderDaemon(pageCount: 20)
        let vm = ReaderViewModel(client: fake)
        vm.aiEnhanceOn = false
        await vm.open(entry: nil, sourcePath: "/tmp/fake-wt-\(UUID().uuidString).cbz", title: "Webtoon", jobId: nil)
        vm.setReadingMode(.webtoon)

        let img = NSImage(size: NSSize(width: 10, height: 10))
        for i in 0..<20 {
            vm.originalImages[i] = img
        }
        vm.webtoonVisibleIndexes = [8, 9, 10]
        vm.evictWebtoonDistantImages(margin: 4)

        // Keeps 4...14, evicts 0...3 and 15...19
        for i in 4...14 {
            #expect(vm.originalImages[i] != nil, "Expected page \(i) to be retained")
        }
        #expect(vm.originalImages[3] == nil)
        #expect(vm.originalImages[15] == nil)

        // Verify metrics cache only recomputes when pixelSizes changes
        let baseline = vm.webtoonMetricsRecomputeCount
        _ = vm.estimatedWebtoonAspect
        _ = vm.webtoonNaturalWidth
        _ = vm.estimatedWebtoonAspect
        #expect(vm.webtoonMetricsRecomputeCount == baseline)

        vm.pixelSizes = [
            0: CGSize(width: 800, height: 1600),
            1: CGSize(width: 800, height: 1200),
            2: CGSize(width: 800, height: 2000)
        ]
        #expect(vm.webtoonMetricsRecomputeCount == baseline + 1)
        #expect(vm.webtoonNaturalWidth == 800)
        #expect(vm.estimatedWebtoonAspect == 2.0)
        _ = vm.estimatedWebtoonAspect
        _ = vm.webtoonNaturalWidth
        #expect(vm.webtoonMetricsRecomputeCount == baseline + 1)
    }

    @Test("evictDistantImages drops duplicate originals when AI enhanced is cached and reloads on compare")
    func evictDistantImagesReleasesDuplicateOriginals() async throws {
        let fake = try FakeReaderDaemon(pageCount: 10)
        let vm = ReaderViewModel(client: fake)
        await vm.open(entry: nil, sourcePath: "/tmp/fake-ev-\(UUID().uuidString).cbz", title: "Evict", jobId: nil)
        vm.aiEnhanceOn = true
        vm.showOriginalComparison = false
        vm.pageIndex = 4
        let origImg = NSImage(size: NSSize(width: 10, height: 10))
        let enhImg = NSImage(size: NSSize(width: 20, height: 20))
        for i in 0..<10 {
            vm.originalImages[i] = origImg
            vm.enhancedImages[i] = enhImg
        }
        vm.evictDistantImages(center: 4, radius: 1)
        #expect(vm.originalImages[4] == nil)
        #expect(vm.originalImages[3] == nil)
        #expect(vm.originalImages[5] == nil)
        #expect(vm.enhancedImages[4] != nil)
        #expect(vm.enhancedImages[3] != nil)
        #expect(vm.enhancedImages[5] != nil)
        #expect(vm.enhancedImages[1] == nil)
        #expect(vm.enhancedImages[7] == nil)

        // Toggling comparison before original finishes decoding falls back to enhanced (no blank flash).
        vm.showOriginalComparison = true
        #expect(vm.displayImage(for: 4) === enhImg)

        // While comparing, eviction preserves the visible original; exiting compare drops it immediately.
        vm.originalImages[4] = origImg
        vm.evictDistantImages(center: 4, radius: 1)
        #expect(vm.originalImages[4] === origImg)
        vm.showOriginalComparison = false
        #expect(vm.originalImages[4] == nil)

        // Default webtoon margin is now 2
        vm.setReadingMode(.webtoon)
        vm.enhancedImages.removeAll()
        for i in 0..<10 { vm.originalImages[i] = origImg }
        vm.webtoonVisibleIndexes = [5]
        vm.evictWebtoonDistantImages()
        for i in 3...7 { #expect(vm.originalImages[i] != nil) }
        #expect(vm.originalImages[2] == nil)
        #expect(vm.originalImages[8] == nil)
    }

    @Test("ReaderBgId HUD foreground maintains >= 7:1 WCAG contrast on dark and light surfaces")
    func readerBgHudContrastInvariant() {
        func relativeLuminance(_ color: NSColor) -> Double {
            let srgb = color.usingColorSpace(.sRGB)!
            func lin(_ c: CGFloat) -> Double {
                let v = Double(c)
                return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * lin(srgb.redComponent) + 0.7152 * lin(srgb.greenComponent) + 0.0722 * lin(srgb.blueComponent)
        }

        for preset in ReaderBgId.allCases {
            let fg = NSColor(preset.hudForeground)
            let bg = preset.onDark
                ? NSColor(srgbRed: 0.11, green: 0.11, blue: 0.13, alpha: 1.0)
                : NSColor(srgbRed: 0.94, green: 0.94, blue: 0.96, alpha: 1.0)
            let l1 = relativeLuminance(fg)
            let l2 = relativeLuminance(bg)
            let ratio = (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
            #expect(ratio >= 7.0, "Low contrast (\(ratio)) for preset \(preset.rawValue)")
        }
    }

    @Test("Stale slow page load from previous book does not overwrite newly opened book")
    @MainActor
    func stalePageLoaderResponseDoesNotOverwriteNewBook() async throws {
        let fake = try FakeReaderDaemon(
            pageCount: 6,
            delayBySourceNs: ["/bookA.cbz": 150_000_000]
        )
        let vm = ReaderViewModel(client: fake)
        vm.aiEnhanceOn = false

        let slowOpen = Task {
            await vm.open(entry: nil, sourcePath: "/bookA.cbz", title: "Book A", jobId: nil)
        }
        try await Task.sleep(for: .milliseconds(20))
        await vm.open(entry: nil, sourcePath: "/bookB.cbz", title: "Book B", jobId: nil)
        await slowOpen.value
        try await Task.sleep(for: .milliseconds(180))

        #expect(vm.sourcePath == "/bookB.cbz")
        #expect(vm.originalFiles[0]?.name.hasPrefix("bookB_") == true)
    }

    @Test("applyAiConfig updates APISR 2x/4x scale and clamps when switching to 2x-only engine")
    func applyAiConfigScaleAndClamping() async throws {
        let prevEngine = UserDefaults.standard.string(forKey: "comic.reader.engine")
        let prevScale = UserDefaults.standard.object(forKey: "comic.enhanceScale")
        let prevNoise = UserDefaults.standard.object(forKey: "comic.enhanceNoise")
        defer {
            if let prevEngine { UserDefaults.standard.set(prevEngine, forKey: "comic.reader.engine") }
            else { UserDefaults.standard.removeObject(forKey: "comic.reader.engine") }
            if let prevScale { UserDefaults.standard.set(prevScale, forKey: "comic.enhanceScale") }
            else { UserDefaults.standard.removeObject(forKey: "comic.enhanceScale") }
            if let prevNoise { UserDefaults.standard.set(prevNoise, forKey: "comic.enhanceNoise") }
            else { UserDefaults.standard.removeObject(forKey: "comic.enhanceNoise") }
        }
        let fake = try FakeReaderDaemon(pageCount: 4)
        let vm = ReaderViewModel(client: fake)
        vm.aiEnhanceOn = false
        vm.engines = [
            EngineInfo(id: "apisr-coreml", label: "APISR", available: true, detail: "", scales: [2, 4], models: []),
            EngineInfo(id: "mangajanai-coreml", label: "MangaJaNai", available: true, detail: "", scales: [2], models: []),
            EngineInfo(id: "span-coreml", label: "SPAN", available: true, detail: "", scales: [2], models: []),
        ]

        vm.applyAiConfig(engineId: "apisr", scale: 4, noise: 0, enableIfOff: false)
        #expect(vm.selectedEngineId == "apisr-coreml")
        #expect(vm.enhanceScale == 4)
        #expect(vm.currentEnhanceOptions().scale == 4)
        #expect(vm.currentEnhanceOptions().engine == "apisr-coreml")
        #expect(vm.currentEnhanceOptions().noiseLevel == nil)

        vm.applyAiConfig(engineId: "span", scale: 4, noise: 2, enableIfOff: false)
        #expect(vm.selectedEngineId == "span-coreml")
        #expect(vm.enhanceScale == 2)
        #expect(vm.currentEnhanceOptions().scale == 2)
        #expect(vm.currentEnhanceOptions().noiseLevel == nil)
    }

    @Test("BookReaderPref decodes legacy JSON cleanly and preserves new per-book AI fields")
    func bookReaderPrefLegacyAndNewJson() throws {
        let legacyJson = #"{"pageIndex":12,"spread":"double","direction":"rtl","fit":"smart","coverOffset":true}"#
        let legacy = try JSONDecoder().decode(BookReaderPref.self, from: Data(legacyJson.utf8))
        #expect(legacy.pageIndex == 12)
        #expect(legacy.spread == .double)
        #expect(legacy.direction == .rtl)
        #expect(legacy.fit == .smart)
        #expect(legacy.coverOffset == true)
        #expect(legacy.aiEngineId == nil)
        #expect(legacy.aiScale == nil)
        #expect(legacy.aiNoise == nil)

        let full = BookReaderPref(
            pageIndex: 5,
            spread: .single,
            direction: .ltr,
            fit: .screen,
            view: .page,
            coverOffset: false,
            aiEngineId: "mangajanai-coreml",
            aiScale: 2,
            aiNoise: 0
        )
        let encoded = try JSONEncoder().encode(full)
        let decoded = try JSONDecoder().decode(BookReaderPref.self, from: encoded)
        #expect(decoded == full)
    }

    @Test("Opening books restores per-book AI config without clobbering global default")
    func perBookAiConfigRestorationAndGlobalDefault() async throws {
        let prevEngine = UserDefaults.standard.string(forKey: "comic.reader.engine")
        let prevScale = UserDefaults.standard.object(forKey: "comic.enhanceScale")
        let prevNoise = UserDefaults.standard.object(forKey: "comic.enhanceNoise")
        let prevAiOn = UserDefaults.standard.object(forKey: "comic.reader.aiOn")
        defer {
            if let prevEngine { UserDefaults.standard.set(prevEngine, forKey: "comic.reader.engine") }
            else { UserDefaults.standard.removeObject(forKey: "comic.reader.engine") }
            if let prevScale { UserDefaults.standard.set(prevScale, forKey: "comic.enhanceScale") }
            else { UserDefaults.standard.removeObject(forKey: "comic.enhanceScale") }
            if let prevNoise { UserDefaults.standard.set(prevNoise, forKey: "comic.enhanceNoise") }
            else { UserDefaults.standard.removeObject(forKey: "comic.enhanceNoise") }
            if let prevAiOn { UserDefaults.standard.set(prevAiOn, forKey: "comic.reader.aiOn") }
            else { UserDefaults.standard.removeObject(forKey: "comic.reader.aiOn") }
        }

        let engines = [
            EngineInfo(id: "apisr-coreml", label: "APISR", available: true, detail: "", scales: [2, 4], models: []),
            EngineInfo(id: "mangajanai-coreml", label: "MangaJaNai", available: true, detail: "", scales: [2], models: []),
            EngineInfo(id: "span-coreml", label: "SPAN", available: true, detail: "", scales: [2], models: []),
        ]
        let fake = try FakeReaderDaemon(pageCount: 4, customEngines: engines)
        let bookA = "/tmp/per-book-a-\(UUID().uuidString).cbz"
        let bookB = "/tmp/per-book-b-\(UUID().uuidString).cbz"

        // Save global default as APISR 4x, and Book A as MangaJaNai 2x (via legacy alias)
        ReaderPrefsStore.saveEngineId("apisr-coreml")
        ReaderPrefsStore.saveEnhanceScale(4)
        ReaderPrefsStore.saveEnhanceNoise(0)
        ReaderPrefsStore.saveBookPref(
            BookReaderPref(pageIndex: 0, aiEngineId: "manga-janai", aiScale: 2, aiNoise: 0),
            source: bookA
        )

        let vm = ReaderViewModel(client: fake)
        vm.aiEnhanceOn = false

        // Book A should restore its per-book config and NOT overwrite global APISR 4x
        await vm.open(entry: nil, sourcePath: bookA, title: "Book A", jobId: nil)
        #expect(vm.selectedEngineId == "mangajanai-coreml")
        #expect(vm.enhanceScale == 2)
        #expect(ReaderPrefsStore.loadEngineId() == "apisr-coreml")
        #expect(ReaderPrefsStore.loadEnhanceScale() == 4)

        // Turning a page on Book A must preserve Book A's saved AI config
        vm.goToPage(2)
        let savedAAfterTurn = ReaderPrefsStore.loadBookPref(source: bookA)
        #expect(savedAAfterTurn.aiEngineId == "mangajanai-coreml")
        #expect(savedAAfterTurn.aiScale == 2)

        // Book B has no per-book AI config so it must inherit global APISR 4x
        await vm.open(entry: nil, sourcePath: bookB, title: "Book B", jobId: nil)
        #expect(vm.selectedEngineId == "apisr-coreml")
        #expect(vm.enhanceScale == 4)

        // Applying config in Book B updates both Book B and global default, and triggers preheat when AI is on
        vm.aiEnhanceOn = true
        vm.applyAiConfig(engineId: "span-coreml", scale: 2, noise: 0, enableIfOff: false)
        let preheated = try await waitUntil {
            await fake.preheatCalls.contains { $0?.engine == "span-coreml" && $0?.scale == 2 }
        }
        #expect(preheated)
        #expect(ReaderPrefsStore.loadBookPref(source: bookB).aiEngineId == "span-coreml")
        #expect(ReaderPrefsStore.loadBookPref(source: bookB).aiScale == 2)
        #expect(ReaderPrefsStore.loadEngineId() == "span-coreml")
        #expect(ReaderPrefsStore.loadEnhanceScale() == 2)
    }

    @Test("Switching from long book to shorter book with per-book AI pref skips stale reload")
    func switchBookSkipsStaleAiReload() async throws {
        let fake = try FakeReaderDaemon(pageCount: 10)
        let longBook = "/tmp/fake-long-\(UUID().uuidString).cbz"
        let shortBook = "/tmp/fake-short-\(UUID().uuidString).cbz"
        defer {
            ReaderPrefsStore.saveBookPref(BookReaderPref(), source: longBook)
            ReaderPrefsStore.saveBookPref(BookReaderPref(), source: shortBook)
        }
        ReaderPrefsStore.saveBookPref(
            BookReaderPref(pageIndex: 0, aiEngineId: "apisr-coreml", aiScale: 4, aiNoise: 0),
            source: shortBook
        )

        let vm = ReaderViewModel(client: fake)
        vm.selectedEngineId = "span-coreml"
        vm.enhanceScale = 2
        await vm.open(entry: nil, sourcePath: longBook, title: "Long", jobId: nil)
        vm.goToPage(8)
        let loadedLongPage = try await waitUntil {
            await fake.prepareCallsBySource.contains { $0.0 == longBook && $0.1.contains(8) }
        }
        #expect(loadedLongPage)

        // Opening shortBook triggers restoreBookOrGlobalAiPref while old pageIndex=8 is still set.
        // Guarding !isApplyingAiConfig must prevent requesting page 8 for shortBook.
        await vm.open(entry: nil, sourcePath: shortBook, title: "Short", jobId: nil)
        try await Task.sleep(for: .milliseconds(50))
        let requestedStalePage = await fake.prepareCallsBySource.contains {
            $0.0 == shortBook && $0.1.contains(8)
        }
        #expect(!requestedStalePage)
        #expect(vm.errorMessage == nil)
    }

    @Test("Double-spread keeps pageIndex+3 and scheduleAiSync re-decodes evicted cached enhanced pages")
    func doubleSpreadRetainsPrefetchAndRedecodesEvicted() async throws {
        let fake = try FakeReaderDaemon(pageCount: 10)
        let vm = ReaderViewModel(client: fake)
        await vm.open(entry: nil, sourcePath: "/tmp/fake-ds-\(UUID().uuidString).cbz", title: "Spread", jobId: nil)
        vm.setReadingMode(.double)
        vm.coverOffset = false
        vm.aiEnhanceOn = true
        vm.pageIndex = 2

        let enhPath = fake.tempDir.appendingPathComponent("enh_0002.png").path
        let enhPath3 = fake.tempDir.appendingPathComponent("enh_0003.png").path
        for idx in 2...5 {
            vm.enhancedFiles[idx] = ReaderPageFile(
                index: UInt32(idx),
                name: String(format: "%03d.png", idx + 1),
                kind: "enhanced",
                path: fake.tempDir.appendingPathComponent(String(format: "enh_%04d.png", idx)).path
            )
        }
        await vm.decodeEnhancedPages([2, 3, 4, 5])
        // Radius 3 in double-spread must retain the entire next spread [4, 5] (pageIndex + 3 == 5).
        #expect(vm.enhancedImages[4] != nil)
        #expect(vm.enhancedImages[5] != nil)

        // Simulate evicted enhanced bitmaps whose enhancedFiles entries are still present.
        vm.enhancedFiles[2] = ReaderPageFile(index: 2, name: "003.png", kind: "enhanced", path: enhPath)
        vm.enhancedFiles[3] = ReaderPageFile(index: 3, name: "004.png", kind: "enhanced", path: enhPath3)
        vm.enhancedImages.removeValue(forKey: 2)
        vm.enhancedImages.removeValue(forKey: 3)
        vm.scheduleAiSync()

        let redecoded = try await waitUntil {
            vm.enhancedImages[2] != nil && vm.enhancedImages[3] != nil
        }
        #expect(redecoded)
    }

    @Test("Content classification samples loaded pages when resuming at a non-zero page")
    func classificationSamplesResumedPages() async throws {
        let fake = try FakeReaderDaemon(pageCount: 10)
        let vm = ReaderViewModel(client: fake)
        await vm.open(entry: nil, sourcePath: "/tmp/fake-resume-\(UUID().uuidString).cbz", title: "Resume", jobId: nil)

        // Simulate resuming at page 5 with pages 0..2 never prepared.
        vm.originalFiles.removeAll()
        vm.detectedContentKind = .unknown
        vm.pageIndex = 5
        for idx in [5, 6] {
            vm.originalFiles[idx] = ReaderPageFile(
                index: UInt32(idx),
                name: String(format: "%03d.png", idx + 1),
                kind: "original",
                path: fake.tempDir.appendingPathComponent(String(format: "orig_%04d.png", idx)).path
            )
        }
        vm.scheduleContentClassificationIfNeeded()
        let classified = try await waitUntil {
            vm.detectedContentKind != .unknown
        }
        #expect(classified)
        #expect(vm.detectedContentKind == .monochrome)
    }

    @Test("ReaderPopoverSurface maintains explicit high-contrast luminance on light and dark canvases")
    func readerPopoverSurfaceContrast() {
        func relativeLuminance(_ color: NSColor) -> Double {
            let srgb = color.usingColorSpace(.sRGB)!
            func lin(_ c: CGFloat) -> Double {
                let v = Double(c)
                return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * lin(srgb.redComponent) + 0.7152 * lin(srgb.greenComponent) + 0.0722 * lin(srgb.blueComponent)
        }

        let lightBg = relativeLuminance(ReaderPopoverSurface.backgroundColor(onDark: false))
        let darkBg = relativeLuminance(ReaderPopoverSurface.backgroundColor(onDark: true))
        #expect(lightBg >= 0.9)
        #expect(darkBg <= 0.05)

        let darkText = relativeLuminance(NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1.0))
        let lightText = relativeLuminance(NSColor(srgbRed: 0.95, green: 0.95, blue: 0.96, alpha: 1.0))
        #expect((lightBg + 0.05) / (darkText + 0.05) >= 10.0)
        #expect((lightText + 0.05) / (darkBg + 0.05) >= 10.0)
    }

    @Test("BookReaderPref decodes legacy JSON missing bookmarks, autoCropMargins, and autoDetectWideSpread")
    func bookReaderPrefDecodesLegacyTier1Fields() throws {
        let legacyJson = #"{"pageIndex":7,"spread":"single","direction":"ltr","fit":"screen","coverOffset":false}"#
        let decoded = try JSONDecoder().decode(BookReaderPref.self, from: Data(legacyJson.utf8))
        #expect(decoded.pageIndex == 7)
        #expect(decoded.bookmarks == [])
        #expect(decoded.autoCropMargins == nil)
        #expect(decoded.autoDetectWideSpread == nil)

        let minimalJson = #"{}"#
        let minimal = try JSONDecoder().decode(BookReaderPref.self, from: Data(minimalJson.utf8))
        #expect(minimal.pageIndex == 0)
        #expect(minimal.spread == .single)
        #expect(minimal.bookmarks == [])
        #expect(minimal.autoCropMargins == nil)
        #expect(minimal.autoDetectWideSpread == nil)

        let populated = BookReaderPref(
            pageIndex: 3,
            bookmarks: [1, 5, 9],
            autoCropMargins: true,
            autoDetectWideSpread: false
        )
        let roundTrip = try JSONDecoder().decode(
            BookReaderPref.self,
            from: try JSONEncoder().encode(populated)
        )
        #expect(roundTrip == populated)
    }

    @Test("toggleBookmark and sortedBookmarks persist across pref save and reload")
    func bookmarkPersistenceAcrossReload() async throws {
        let prevCrop = UserDefaults.standard.object(forKey: "comic.reader.autoCropMargins")
        let prevWide = UserDefaults.standard.object(forKey: "comic.reader.autoDetectWideSpread")
        defer {
            if let prevCrop { UserDefaults.standard.set(prevCrop, forKey: "comic.reader.autoCropMargins") }
            else { UserDefaults.standard.removeObject(forKey: "comic.reader.autoCropMargins") }
            if let prevWide { UserDefaults.standard.set(prevWide, forKey: "comic.reader.autoDetectWideSpread") }
            else { UserDefaults.standard.removeObject(forKey: "comic.reader.autoDetectWideSpread") }
        }

        UserDefaults.standard.removeObject(forKey: "comic.reader.autoCropMargins")
        UserDefaults.standard.removeObject(forKey: "comic.reader.autoDetectWideSpread")
        #expect(ReaderPrefsStore.loadAutoCropMargins() == false)
        #expect(ReaderPrefsStore.loadAutoDetectWideSpread() == true)

        let fake = try FakeReaderDaemon(pageCount: 10)
        let source = "/tmp/fake-bookmarks-\(UUID().uuidString).cbz"
        let vm = ReaderViewModel(client: fake)
        vm.aiEnhanceOn = false
        await vm.open(entry: nil, sourcePath: source, title: "Bookmarks Book", jobId: nil)

        vm.toggleBookmark(page: 8)
        vm.toggleBookmark(page: 2)
        vm.toggleBookmark(page: 5)
        #expect(vm.sortedBookmarks == [2, 5, 8])
        #expect(vm.isBookmarked(5) == true)
        #expect(vm.isBookmarked(1) == false)

        vm.toggleBookmark(page: 5)
        #expect(vm.sortedBookmarks == [2, 8])
        #expect(vm.isBookmarked(5) == false)

        vm.autoCropMargins = true
        vm.autoDetectWideSpread = false

        let reloaded = ReaderViewModel(client: fake)
        reloaded.aiEnhanceOn = false
        await reloaded.open(entry: nil, sourcePath: source, title: "Bookmarks Book", jobId: nil)
        #expect(reloaded.sortedBookmarks == [2, 8])
        #expect(reloaded.autoCropMargins == true)
        #expect(reloaded.autoDetectWideSpread == false)
    }

    @Test("ReaderCollectionContext navigation properties and double-press next volume prompt")
    func collectionContextAndDoublePressNextVolume() async throws {
        let vol1 = LibraryEntry(id: "v1", path: "/tmp/v1.cbz", kind: "cbz", title: "Vol 1", pageCount: 3, addedAt: "2026-01-01")
        let vol2 = LibraryEntry(id: "v2", path: "/tmp/v2.cbz", kind: "cbz", title: "Vol 2", pageCount: 3, addedAt: "2026-01-02")
        let vol3 = LibraryEntry(id: "v3", path: "/tmp/v3.cbz", kind: "cbz", title: "Vol 3", pageCount: 3, addedAt: "2026-01-03")

        let ctx0 = ReaderCollectionContext(collectionId: "c1", collectionTitle: "Series", volumes: [vol1, vol2, vol3], currentIndex: 0)
        #expect(ctx0.previousVolume == nil)
        #expect(ctx0.nextVolume == vol2)

        let ctx1 = ReaderCollectionContext(collectionId: "c1", collectionTitle: "Series", volumes: [vol1, vol2, vol3], currentIndex: 1)
        #expect(ctx1.previousVolume == vol1)
        #expect(ctx1.nextVolume == vol3)

        let ctx2 = ReaderCollectionContext(collectionId: "c1", collectionTitle: "Series", volumes: [vol1, vol2, vol3], currentIndex: 2)
        #expect(ctx2.previousVolume == vol2)
        #expect(ctx2.nextVolume == nil)

        let fake = try FakeReaderDaemon(pageCount: 3)
        let vm = ReaderViewModel(client: fake)
        vm.aiEnhanceOn = false
        var switchedTo: LibraryEntry?
        vm.onSwitchVolume = { entry in
            switchedTo = entry
        }

        await vm.open(entry: vol1, sourcePath: "/tmp/col-v1-\(UUID().uuidString).cbz", title: "Vol 1", jobId: nil, collectionContext: ctx0)
        vm.goToPage(2)
        #expect(vm.showNextVolumePrompt == false)

        // First press at last page reveals prompt without switching yet
        vm.step(1)
        #expect(vm.showNextVolumePrompt == true)
        #expect(switchedTo == nil)

        // Stepping back dismisses prompt
        vm.step(-1)
        #expect(vm.showNextVolumePrompt == false)

        // Return to last page and double-press forward to switch
        vm.goToPage(2)
        vm.step(1)
        #expect(vm.showNextVolumePrompt == true)
        vm.step(1)

        let didSwitch = try await waitUntil {
            switchedTo == vol2
        }
        #expect(didSwitch)
        #expect(vm.showNextVolumePrompt == false)

        // Final volume has no nextVolume: stepping forward shows toast, not prompt
        vm.collectionContext = ctx2
        vm.goToPage(2)
        vm.step(1)
        #expect(vm.showNextVolumePrompt == false)
        #expect(vm.edgeToast == "已是最后一页")
    }

    @Test("PageExporter.suggestedFileName sanitizes invalid characters and uses 1-based page number")
    func pageExporterSuggestedFileName() {
        #expect(
            PageExporter.suggestedFileName(title: "My: Comic/Vol? *1*", pageIndex: 0, fileExtension: ".JPG")
                == "My_ Comic_Vol_ _1_p1.jpg"
        )
        #expect(
            PageExporter.suggestedFileName(title: "   ///   ", pageIndex: 11, fileExtension: "")
                == "page_p12.png"
        )
        #expect(
            PageExporter.suggestedFileName(title: "海贼王 第100卷.", pageIndex: -3, fileExtension: "webp")
                == "海贼王 第100卷_p1.webp"
        )
    }
}
