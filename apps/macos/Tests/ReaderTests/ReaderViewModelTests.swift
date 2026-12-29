import AppKit
@testable import DaemonClient
import Foundation
@testable import Reader
import Testing

private actor FakeReaderDaemon: ReaderDaemonServing {
    let tempDir: URL
    let pageCount: Int
    var prepareCalls: [[UInt32]] = []
    var lookupCalls: [[UInt32]] = []
    var enhanceCalls: [[UInt32]] = []
    var cancelCount = 0
    var unloadCount = 0
    var touchCalls: [(String, UInt32?)] = []
    var delayBySourceNs: [String: UInt64] = [:]

    init(pageCount: Int = 10, delayBySourceNs: [String: UInt64] = [:]) throws {
        self.pageCount = pageCount
        self.delayBySourceNs = delayBySourceNs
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
        [
            EngineInfo(
                id: "realcugan-coreml",
                label: "Real-CUGAN Core ML",
                available: true,
                detail: "test",
                scales: [2],
                models: [EngineModelInfo(id: "up2x-conservative", label: "保守")]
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

    func preheatReaderEngine(options: EnhanceOptionsDto?) async throws {}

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

@Suite("ReaderViewModel Tests")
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
        let fake = try FakeReaderDaemon(pageCount: 4)
        let vm = ReaderViewModel(client: fake)
        vm.aiEnhanceOn = false
        vm.engines = [
            EngineInfo(id: "realcugan-coreml", label: "Real-CUGAN", available: true, detail: "", scales: [2], models: [EngineModelInfo(id: "n0", label: "保守")]),
            EngineInfo(id: "apisr-coreml", label: "APISR", available: true, detail: "", scales: [2, 4], models: []),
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
}
