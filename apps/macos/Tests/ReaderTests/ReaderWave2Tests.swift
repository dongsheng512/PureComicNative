import AppKit
import CoreGraphics
@testable import DaemonClient
import Foundation
import PDFKit
@testable import Reader
import Testing

private actor StubReaderDaemon: ReaderDaemonServing {
    let tempDir: URL
    let pages: [ReaderPageMeta]

    init(pageCount: Int = 8, pageNames: [String]? = nil) throws {
        self.tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("purecomic-wave2-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        self.pages = (0..<pageCount).map { idx in
            let name = pageNames.flatMap { $0.indices.contains(idx) ? $0[idx] : nil }
                ?? String(format: "%03d.png", idx + 1)
            return ReaderPageMeta(index: UInt32(idx), name: name, status: "pending", kind: "original")
        }
        for i in 0..<pageCount {
            let url = tempDir.appendingPathComponent(String(format: "p_%04d.png", i))
            try Self.writePng(to: url, width: 32, height: 48)
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private static func writePng(to url: URL, width: Int, height: Int) throws {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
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
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        try rep.representation(using: .png, properties: [:])!.write(to: url)
    }

    func listEngines() async throws -> [EngineInfo] {
        [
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

    func touchLibrary(path: String, page: UInt32?) async throws {}

    func getReaderState(source: String?, jobId: String?) async throws -> ReaderState {
        ReaderState(
            jobId: jobId,
            source: source ?? "/tmp/wave2.cbz",
            title: "Wave2 Book",
            pageCount: UInt32(pages.count),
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
        pageIndexes.map { idx in
            ReaderPageFile(
                index: idx,
                name: String(format: "%03d.png", idx + 1),
                kind: "original",
                path: tempDir.appendingPathComponent(String(format: "p_%04d.png", idx)).path
            )
        }
    }

    func enhanceReaderPages(
        source: String?,
        jobId: String?,
        pageIndexes: [UInt32],
        options: EnhanceOptionsDto?
    ) async throws -> [ReaderPageFile] { [] }

    func lookupReaderEnhancePages(
        source: String?,
        jobId: String?,
        pageIndexes: [UInt32],
        options: EnhanceOptionsDto?
    ) async throws -> [ReaderPageFile] { [] }

    func preheatReaderEngine(options: EnhanceOptionsDto?) async throws {}
    func cancelReaderEnhance() async throws {}
    func unloadReaderModels() async throws {}
    func readerEnhanceCacheStats() async throws -> EnhanceCacheStats {
        EnhanceCacheStats(bytes: 0, files: 0, maxBytes: 1, maxFiles: 1)
    }
    func clearReaderEnhanceCache() async throws -> EnhanceCacheClearResult {
        EnhanceCacheClearResult(removed: 0, bytesFreed: 0)
    }
}

private actor ReadTimeRecorder {
    var calls: [(path: String, seconds: UInt64)] = []
    func record(path: String, seconds: UInt64) {
        calls.append((path, seconds))
    }
}

@Suite("ReaderTocBuilder Tests")
struct ReaderTocBuilderTests {
    @Test("Multi-folder chapters emit ordered TOC items and highlight active chapter")
    func multiFolderChapters() {
        let pages: [ReaderPageMeta] = [
            ReaderPageMeta(index: 0, name: "Chapter 01/001.jpg", status: "ok", kind: "original"),
            ReaderPageMeta(index: 1, name: "Chapter 01/002.jpg", status: "ok", kind: "original"),
            ReaderPageMeta(index: 2, name: "Chapter 02/001.jpg", status: "ok", kind: "original"),
            ReaderPageMeta(index: 3, name: "Chapter 02/002.jpg", status: "ok", kind: "original"),
            ReaderPageMeta(index: 4, name: "卷03/p01.png", status: "ok", kind: "original"),
        ]
        let items = ReaderTocBuilder.folderChapters(from: pages)
        #expect(items.count == 3)
        #expect(items.map(\.title) == ["Chapter 01", "Chapter 02", "卷03"])
        #expect(items.map(\.pageIndex) == [0, 2, 4])
        #expect(items.allSatisfy { $0.level == 0 })

        #expect(ReaderTocBuilder.activeItemId(in: items, currentPage: 0) == items[0].id)
        #expect(ReaderTocBuilder.activeItemId(in: items, currentPage: 1) == items[0].id)
        #expect(ReaderTocBuilder.activeItemId(in: items, currentPage: 3) == items[1].id)
        #expect(ReaderTocBuilder.activeItemId(in: items, currentPage: 4) == items[2].id)
    }

    @Test("Common leading root folder is stripped cleanly")
    func stripsCommonRootFolder() {
        let pages: [ReaderPageMeta] = [
            ReaderPageMeta(index: 0, name: "MyManga/Ch01/001.jpg", status: "ok", kind: "original"),
            ReaderPageMeta(index: 1, name: "MyManga/Ch01/002.jpg", status: "ok", kind: "original"),
            ReaderPageMeta(index: 2, name: "MyManga/Ch02/001.jpg", status: "ok", kind: "original"),
        ]
        let items = ReaderTocBuilder.folderChapters(from: pages)
        #expect(items.map(\.title) == ["Ch01", "Ch02"])
        #expect(items.map(\.pageIndex) == [0, 2])
    }

    @Test("Single folder or flat file list returns empty TOC")
    func singleFolderOrFlatReturnsEmpty() {
        let singleFolder: [ReaderPageMeta] = [
            ReaderPageMeta(index: 0, name: "Chapter 01/001.jpg", status: "ok", kind: "original"),
            ReaderPageMeta(index: 1, name: "Chapter 01/002.jpg", status: "ok", kind: "original"),
        ]
        #expect(ReaderTocBuilder.folderChapters(from: singleFolder).isEmpty)

        let flat: [ReaderPageMeta] = [
            ReaderPageMeta(index: 0, name: "001.jpg", status: "ok", kind: "original"),
            ReaderPageMeta(index: 1, name: "002.jpg", status: "ok", kind: "original"),
        ]
        #expect(ReaderTocBuilder.folderChapters(from: flat).isEmpty)
    }

    @Test("Extracts nested PDF outline entries mapped to 0-based page indexes")
    func pdfOutlineExtraction() throws {
        let pdfURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("purecomic-toc-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: pdfURL) }

        let doc = PDFDocument()
        for _ in 0..<4 {
            doc.insert(PDFPage(), at: doc.pageCount)
        }
        let root = PDFOutline()
        let ch1 = PDFOutline()
        ch1.label = "第一话"
        ch1.destination = PDFDestination(page: doc.page(at: 0)!, at: .zero)
        let sub = PDFOutline()
        sub.label = "第一节"
        sub.destination = PDFDestination(page: doc.page(at: 1)!, at: .zero)
        ch1.insertChild(sub, at: 0)

        let ch2 = PDFOutline()
        ch2.label = "第二话"
        ch2.destination = PDFDestination(page: doc.page(at: 3)!, at: .zero)

        root.insertChild(ch1, at: 0)
        root.insertChild(ch2, at: 1)
        doc.outlineRoot = root
        #expect(doc.write(to: pdfURL))

        let items = ReaderTocBuilder.build(sourcePath: pdfURL.path, pages: [])
        #expect(items.count == 3)
        #expect(items.map(\.title) == ["第一话", "第一节", "第二话"])
        #expect(items.map(\.pageIndex) == [0, 1, 3])
        #expect(items.map(\.level) == [0, 1, 0])
    }
}

@Suite("ReaderPrefs Wave 2 Persistence Tests", .serialized)
struct ReaderWave2PrefsTests {
    @Test("ReaderKeyPreset action mapping covers all presets")
    func keyPresetMapping() {
        #expect(ReaderKeyPreset.standard.action(for: "a") == nil)
        #expect(ReaderKeyPreset.standard.action(for: "h") == nil)

        #expect(ReaderKeyPreset.wasd.action(for: "a") == .visualLeft)
        #expect(ReaderKeyPreset.wasd.action(for: "d") == .visualRight)
        #expect(ReaderKeyPreset.wasd.action(for: "w") == .stepBackward)
        #expect(ReaderKeyPreset.wasd.action(for: "s") == .stepForward)
        #expect(ReaderKeyPreset.wasd.action(for: "h") == nil)

        #expect(ReaderKeyPreset.vim.action(for: "h") == .visualLeft)
        #expect(ReaderKeyPreset.vim.action(for: "l") == .visualRight)
        #expect(ReaderKeyPreset.vim.action(for: "k") == .stepBackward)
        #expect(ReaderKeyPreset.vim.action(for: "j") == .stepForward)
        #expect(ReaderKeyPreset.vim.action(for: "a") == nil)

        #expect(ReaderKeyPreset.oneHand.action(for: "z") == .stepBackward)
        #expect(ReaderKeyPreset.oneHand.action(for: "x") == .stepForward)
        #expect(ReaderKeyPreset.oneHand.action(for: "j") == nil)
    }

    @Test("ReaderColorFilter, hybridBwRouting, and keyPreset persist in UserDefaults")
    func persistenceRoundTrip() {
        let defaults = UserDefaults.standard
        let keys = [
            "comic.reader.colorFilter",
            "comic.reader.hybridBwRouting",
            "comic.reader.keyPreset",
        ]
        let saved = Dictionary(uniqueKeysWithValues: keys.map { ($0, defaults.object(forKey: $0)) })
        defer {
            for k in keys {
                if let val = saved[k] ?? nil {
                    defaults.set(val, forKey: k)
                } else {
                    defaults.removeObject(forKey: k)
                }
            }
        }

        for k in keys { defaults.removeObject(forKey: k) }

        #expect(ReaderPrefsStore.loadColorFilter() == .identity)
        #expect(ReaderPrefsStore.loadHybridBwRouting() == false)
        #expect(ReaderPrefsStore.loadKeyPreset() == .standard)

        let custom = ReaderColorFilter(deyellow: 0.45, contrast: 1.18, gamma: 0.92, warmNight: 0.35)
        ReaderPrefsStore.saveColorFilter(custom)
        #expect(ReaderPrefsStore.loadColorFilter() == custom)

        ReaderPrefsStore.saveHybridBwRouting(true)
        #expect(ReaderPrefsStore.loadHybridBwRouting() == true)

        ReaderPrefsStore.saveKeyPreset(.vim)
        #expect(ReaderPrefsStore.loadKeyPreset() == .vim)
    }
}

@Suite("ReaderViewModel Wave 2 Live Wiring Tests", .serialized)
@MainActor
struct ReaderViewModelWave2Tests {
    @Test("Wide-page auto-detection triggers solo spread and respects autoDetectWideSpread toggle")
    func widePageAutoDetectionSoloSpread() async throws {
        let defaults = UserDefaults.standard
        let prevAutoWide = defaults.object(forKey: "comic.reader.autoDetectWideSpread")
        defer {
            if let prevAutoWide {
                defaults.set(prevAutoWide, forKey: "comic.reader.autoDetectWideSpread")
            } else {
                defaults.removeObject(forKey: "comic.reader.autoDetectWideSpread")
            }
        }
        defaults.set(true, forKey: "comic.reader.autoDetectWideSpread")

        let daemon = try StubReaderDaemon(pageCount: 7)
        let vm = ReaderViewModel(client: daemon)
        await vm.open(
            entry: nil,
            sourcePath: "/tmp/wave2-wide-\(UUID().uuidString).cbz",
            title: "Wide Test",
            jobId: nil
        )

        vm.setSpread(.double)
        vm.setCoverOffset(false)
        // Portrait pages except index 2 which is a landscape spread (1600x1000, ratio 1.6 > 1.15)
        vm.pixelSizes = [
            0: CGSize(width: 800, height: 1200),
            1: CGSize(width: 800, height: 1200),
            2: CGSize(width: 1600, height: 1000),
            3: CGSize(width: 800, height: 1200),
            4: CGSize(width: 800, height: 1200),
            5: CGSize(width: 800, height: 1200),
            6: CGSize(width: 800, height: 1200),
        ]

        #expect(vm.widePages == [2])
        #expect(vm.visibleIndexes == [0, 1])

        // Step forward lands on solo wide page [2]
        vm.step(1)
        #expect(vm.pageIndex == 2)
        #expect(vm.visibleIndexes == [2])

        // Step forward again re-pairs [3, 4]
        vm.step(1)
        #expect(vm.pageIndex == 3)
        #expect(vm.visibleIndexes == [3, 4])

        // Disabling autoDetectWideSpread falls back to rigid pairing [2, 3]
        vm.goToPage(2)
        #expect(vm.visibleIndexes == [2])
        vm.autoDetectWideSpread = false
        #expect(vm.visibleIndexes == [2, 3])
        vm.autoDetectWideSpread = true
        #expect(vm.visibleIndexes == [2])

        await vm.closeReader()
    }

    @Test("Zero-copy crop toggles instantly and preserves cached cropRects")
    func zeroCopyCropToggle() async throws {
        let daemon = try StubReaderDaemon(pageCount: 4)
        let vm = ReaderViewModel(client: daemon)
        await vm.open(
            entry: nil,
            sourcePath: "/tmp/wave2-crop-\(UUID().uuidString).cbz",
            title: "Crop Test",
            jobId: nil
        )
        let crop = CGRect(x: 0.08, y: 0.1, width: 0.84, height: 0.8)
        vm.cropRects[0] = crop
        vm.autoCropMargins = false
        #expect(vm.activeCropRect(for: 0) == MarginCropAnalyzer.fullRect)
        vm.autoCropMargins = true
        #expect(vm.activeCropRect(for: 0) == crop)
        await vm.closeReader()
        #expect(vm.cropRects.isEmpty)
    }

    @Test("Pinch zoom pan anchors cursor point and layerContentsRect flips y properly")
    func pinchZoomAndContentsRectMath() {
        // Zooming 1x -> 2x centered at (+100, +50) shifts pan by (-100, -50) so that point stays put.
        let pan = ReaderCanvasMath.pinchZoomPan(
            cursorPoint: CGPoint(x: 600, y: 450),
            viewportSize: CGSize(width: 1000, height: 800),
            currentPan: .zero,
            oldZoom: 1.0,
            newZoom: 2.0,
            baseContentSize: CGSize(width: 800, height: 700)
        )
        #expect(abs(pan.x - (-100)) < 0.001)
        #expect(abs(pan.y - (-50)) < 0.001)

        // Zooming back to 1.0 resets pan to zero.
        let reset = ReaderCanvasMath.pinchZoomPan(
            cursorPoint: CGPoint(x: 600, y: 450),
            viewportSize: CGSize(width: 1000, height: 800),
            currentPan: pan,
            oldZoom: 2.0,
            newZoom: 1.0,
            baseContentSize: CGSize(width: 800, height: 700)
        )
        #expect(reset == .zero)

        let topLeft = CGRect(x: 0.1, y: 0.2, width: 0.7, height: 0.5)
        let unflipped = ReaderCanvasMath.layerContentsRect(fromTopLeftCrop: topLeft, contentsAreFlipped: false)
        #expect(abs(unflipped.origin.x - 0.1) < 0.0001)
        #expect(abs(unflipped.origin.y - 0.3) < 0.0001) // 1 - (0.2 + 0.5) = 0.3
        #expect(abs(unflipped.size.width - 0.7) < 0.0001)
        #expect(abs(unflipped.size.height - 0.5) < 0.0001)

        let flipped = ReaderCanvasMath.layerContentsRect(fromTopLeftCrop: topLeft, contentsAreFlipped: true)
        #expect(flipped == topLeft)
    }

    @Test("Read-time hook flushes elapsed >= 5s on close and ignores shorter sessions")
    func readTimeTrackingHook() async throws {
        let daemon = try StubReaderDaemon(pageCount: 3)
        let recorder = ReadTimeRecorder()
        let vm = ReaderViewModel(client: daemon)
        vm.onRecordReadTime = { path, seconds in
            await recorder.record(path: path, seconds: seconds)
        }

        let bookA = "/tmp/wave2-time-a-\(UUID().uuidString).cbz"
        await vm.open(entry: nil, sourcePath: bookA, title: "A", jobId: nil)
        vm.sessionReadStart = Date().addingTimeInterval(-2)
        await vm.closeReader()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await recorder.calls.isEmpty)

        let bookB = "/tmp/wave2-time-b-\(UUID().uuidString).cbz"
        await vm.open(entry: nil, sourcePath: bookB, title: "B", jobId: nil)
        vm.sessionReadStart = Date().addingTimeInterval(-17.8)
        await vm.closeReader()
        try? await Task.sleep(for: .milliseconds(30))
        let recorded = await recorder.calls
        #expect(recorded.count == 1)
        #expect(recorded[0].path == bookB)
        #expect(recorded[0].seconds >= 17)
    }

    @Test("currentEnhanceOptions passes hybridBw only for APISR 2x when hybridBwRouting is enabled")
    func hybridBwEnhanceOptionsWiring() async throws {
        let defaults = UserDefaults.standard
        let keys = ["comic.reader.engine", "comic.enhanceScale", "comic.reader.hybridBwRouting"]
        let saved = Dictionary(uniqueKeysWithValues: keys.map { ($0, defaults.object(forKey: $0)) })
        defer {
            for k in keys {
                if let val = saved[k] ?? nil {
                    defaults.set(val, forKey: k)
                } else {
                    defaults.removeObject(forKey: k)
                }
            }
        }

        let daemon = try StubReaderDaemon(pageCount: 2)
        let vm = ReaderViewModel(client: daemon)
        vm.selectedEngineId = "apisr-coreml"
        vm.enhanceScale = 2
        vm.hybridBwRouting = false
        #expect(vm.currentEnhanceOptions().hybridBw == nil)

        vm.hybridBwRouting = true
        #expect(vm.currentEnhanceOptions().hybridBw == true)

        vm.enhanceScale = 4
        #expect(vm.currentEnhanceOptions().hybridBw == nil)

        vm.enhanceScale = 2
        vm.selectedEngineId = "mangajanai-coreml"
        #expect(vm.currentEnhanceOptions().hybridBw == nil)
    }
}
