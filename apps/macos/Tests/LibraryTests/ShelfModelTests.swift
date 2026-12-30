import AppKit
import DaemonClient
import DesignSystem
import Foundation
@testable import Library
import Testing

private func makeEntry(
    id: String,
    title: String,
    path: String? = nil,
    pageCount: UInt32 = 20,
    lastReadPage: UInt32 = 0,
    addedAt: String = "2026-01-01T00:00:00Z",
    lastOpenedAt: String? = nil,
    missing: Bool = false,
    outputPath: String? = nil,
    offlineReason: String? = nil,
    starred: Bool = false,
    tags: [String] = [],
    readSeconds: UInt64 = 0
) -> LibraryEntry {
    LibraryEntry(
        id: id,
        path: path ?? "/tmp/comics/\(id).cbz",
        kind: "cbz",
        title: title,
        pageCount: pageCount,
        coverPath: nil,
        coverLen: nil,
        coverMtime: nil,
        lastReadPage: lastReadPage,
        addedAt: addedAt,
        lastOpenedAt: lastOpenedAt,
        jobId: nil,
        enhanceState: "none",
        outputPath: outputPath,
        missing: missing,
        offlineReason: offlineReason,
        starred: starred,
        tags: tags,
        readSeconds: readSeconds
    )
}

@Suite("ShelfModel Tests")
struct ShelfModelTests {
    @Test("Collection grouping deduplicates entries and matches search")
    func collectionGroupingAndSearch() {
        let e1 = makeEntry(id: "e1", title: "Vol 1", path: "/comics/onepiece/v1.cbz")
        let e2 = makeEntry(id: "e2", title: "Vol 2", path: "/comics/onepiece/v2.cbz")
        let e3 = makeEntry(id: "e3", title: "Standalone", path: "/comics/standalone.cbz")
        let col = LibraryCollection(id: "c1", title: "One Piece", entryIds: ["e1", "e2"], coverEntryId: "e2")

        let all = ShelfModel.buildShelf(
            entries: [e1, e2, e3],
            collections: [col],
            query: "",
            filter: .all,
            sort: .title
        )
        #expect(all.count == 2)

        let matchedByVolume = ShelfModel.buildShelf(
            entries: [e1, e2, e3],
            collections: [col],
            query: "Vol 2",
            filter: .all,
            sort: .title
        )
        #expect(matchedByVolume.count == 1)
        if case .collection(let matchedCol, let vols) = matchedByVolume[0] {
            #expect(matchedCol.id == "c1")
            #expect(ShelfModel.coverVolume(collection: matchedCol, volumes: vols)?.id == "e2")
        } else {
            Issue.record("Expected collection match")
        }
    }

    @Test("Book and collection status filters and continueVolume")
    func statusAndContinueVolume() {
        let unread = makeEntry(id: "u", title: "Unread", pageCount: 10, lastReadPage: 0)
        let reading = makeEntry(id: "r", title: "Reading", pageCount: 10, lastReadPage: 4, lastOpenedAt: "2026-02-01T00:00:00Z")
        let finished = makeEntry(id: "f", title: "Finished", pageCount: 10, lastReadPage: 9)
        let missing = makeEntry(id: "m", title: "Missing", pageCount: 10, lastReadPage: 5, lastOpenedAt: "2026-03-01T00:00:00Z", missing: true)

        #expect(ShelfModel.bookStatus(entry: unread, page: unread.lastReadPage) == .unread)
        #expect(ShelfModel.bookStatus(entry: reading, page: reading.lastReadPage) == .reading)
        #expect(ShelfModel.bookStatus(entry: finished, page: finished.lastReadPage) == .finished)
        #expect(ShelfModel.bookStatus(entry: missing, page: missing.lastReadPage) == .missing)

        #expect(ShelfModel.collectionStatus(volumes: [unread, finished], progressOf: \.lastReadPage) == .reading)

        // continueVolume skips missing volumes even if missing has newer timestamp
        let target = ShelfModel.continueVolume(volumes: [unread, reading, missing])
        #expect(target?.id == "r")

        let enhancedFallback = makeEntry(
            id: "ef",
            title: "EnhancedOnly",
            pageCount: 10,
            lastReadPage: 2,
            missing: true,
            outputPath: "/tmp/enhanced.cbz"
        )
        #expect(ShelfModel.canOpen(enhancedFallback) == true)
        #expect(ShelfModel.isEnhancedFallbackOnly(enhancedFallback) == true)
        #expect(ShelfModel.bookStatus(entry: enhancedFallback, page: enhancedFallback.lastReadPage) == .reading)
        #expect(ShelfModel.isEnhancedFallbackOnly(missing) == false)
    }

    @Test("Sort modes recent, added, title, progress")
    func sortModes() {
        let a = makeEntry(id: "a", title: "Alpha", pageCount: 10, lastReadPage: 2, addedAt: "2026-01-01T00:00:00Z", lastOpenedAt: "2026-01-10T00:00:00Z")
        let b = makeEntry(id: "b", title: "Beta", pageCount: 10, lastReadPage: 8, addedAt: "2026-01-05T00:00:00Z", lastOpenedAt: "2026-01-06T00:00:00Z")

        let byRecent = ShelfModel.buildShelf(entries: [a, b], collections: [], query: "", filter: .all, sort: .recent)
        #expect(byRecent.first?.id == "book:a")

        let byAdded = ShelfModel.buildShelf(entries: [a, b], collections: [], query: "", filter: .all, sort: .added)
        #expect(byAdded.first?.id == "book:b")

        let byTitle = ShelfModel.buildShelf(entries: [b, a], collections: [], query: "", filter: .all, sort: .title)
        #expect(byTitle.first?.id == "book:a")

        let byProgress = ShelfModel.buildShelf(entries: [a, b], collections: [], query: "", filter: .all, sort: .progress)
        #expect(byProgress.first?.id == "book:b")
    }

    @Test("ImportModalState progress flags and fraction clamping")
    func importModalStateHelpers() {
        let scanning = ImportModalState(phase: .scanning, title: "扫描中", subtitle: "folder", completed: 0, total: 0)
        #expect(scanning.isInProgress)
        #expect(scanning.isIndeterminate)
        #expect(scanning.fraction == 0)

        let single = ImportModalState(phase: .importing, title: "导入中", subtitle: "book.cbz", completed: 0, total: 1)
        #expect(single.isInProgress)
        #expect(single.isIndeterminate)

        let batchStart = ImportModalState(phase: .importing, title: "批量", subtitle: "a.cbz", completed: 0, total: 4)
        #expect(!batchStart.isIndeterminate)
        #expect(batchStart.fraction == 0)

        let batchMid = ImportModalState(phase: .importing, title: "批量", subtitle: "b.cbz", completed: 2, total: 4)
        #expect(batchMid.fraction == 0.5)

        let clamped = ImportModalState(phase: .importing, title: "批量", subtitle: "c.cbz", completed: 10, total: 4)
        #expect(clamped.fraction == 1.0)

        let done = ImportModalState(phase: .success, title: "完成", subtitle: "ok", completed: 4, total: 4)
        #expect(!done.isInProgress)
    }

    @Test("ShelfModel.computeCollectionReorder computes target order and adjacent steps")
    func collectionReorder() {
        let down = ShelfModel.computeCollectionReorder(
            ids: ["a", "b", "c", "d"],
            fromOffsets: IndexSet(integer: 0),
            toOffset: 3
        )
        #expect(down.updated == ["b", "c", "a", "d"])
        #expect(down.steps.count == 2)
        #expect(down.steps.allSatisfy { $0.entryId == "a" && $0.delta == 1 })

        let up = ShelfModel.computeCollectionReorder(
            ids: ["a", "b", "c", "d"],
            fromOffsets: IndexSet(integer: 3),
            toOffset: 1
        )
        #expect(up.updated == ["a", "d", "b", "c"])
        #expect(up.steps.count == 2)
        #expect(up.steps.allSatisfy { $0.entryId == "d" && $0.delta == -1 })

        let noop = ShelfModel.computeCollectionReorder(
            ids: ["a", "b", "c"],
            fromOffsets: IndexSet(integer: 1),
            toOffset: 1
        )
        #expect(noop.updated == ["a", "b", "c"])
        #expect(noop.steps.isEmpty)
    }

    @Test("CoverDiskCache stores, loads, and prunes beyond maxEntries")
    func coverDiskCacheRoundTripAndPrune() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("purecomic-cover-disk-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = CoverDiskCache(directoryURL: dir, maxEntries: 2)
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 16,
            pixelsHigh: 24,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        let cg = rep.cgImage!

        cache.store(cg, forKey: "k1")
        #expect(cache.loadCGImage(forKey: "k1", maxPixelSize: 64) != nil)

        cache.store(cg, forKey: "k2")
        cache.store(cg, forKey: "k3")
        cache.pruneIfNeeded()
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        #expect(files.count <= 2)
    }

    @Test("Unified entryProgressRatio matches ShelfModel.progressRatio and UI progress")
    func unifiedProgressRatioFormula() {
        let unread = makeEntry(id: "u", title: "Unread", pageCount: 10, lastReadPage: 0)
        let mid = makeEntry(id: "m", title: "Mid", pageCount: 10, lastReadPage: 4)
        let last = makeEntry(id: "l", title: "Last", pageCount: 10, lastReadPage: 9)
        let empty = makeEntry(id: "z", title: "Empty", pageCount: 0, lastReadPage: 0)

        #expect(ShelfModel.entryProgressRatio(unread) == 0.0)
        #expect(abs(ShelfModel.entryProgressRatio(mid) - 0.5) < 0.0001)
        #expect(ShelfModel.entryProgressRatio(last) == 1.0)
        #expect(ShelfModel.entryProgressRatio(empty) == 0.0)

        #expect(ShelfModel.progressRatio(.book(mid)) == ShelfModel.entryProgressRatio(mid))
        let col = LibraryCollection(id: "c", title: "Col", entryIds: ["u", "m"], coverEntryId: nil)
        #expect(abs(ShelfModel.progressRatio(.collection(col, volumes: [unread, mid])) - 0.25) < 0.0001)
    }

    @Test("ShelfModel.computeFilterCounts matches buildShelf across all filters")
    func computeFilterCountsMatchesBuildShelf() {
        let unread = makeEntry(id: "u", title: "Unread", pageCount: 10, lastReadPage: 0)
        let reading = makeEntry(id: "r", title: "Reading", pageCount: 10, lastReadPage: 3)
        let finished = makeEntry(id: "f", title: "Finished", pageCount: 10, lastReadPage: 9)
        let missing = makeEntry(id: "m", title: "Missing", pageCount: 10, lastReadPage: 0, missing: true)
        let col = LibraryCollection(id: "c1", title: "Series", entryIds: ["u", "f"], coverEntryId: nil)

        let entries = [unread, reading, finished, missing]
        let collections = [col]
        let counts = ShelfModel.computeFilterCounts(entries: entries, collections: collections)

        for target in LibraryFilter.allCases {
            let expected = ShelfModel.buildShelf(
                entries: entries,
                collections: collections,
                query: "",
                filter: target,
                sort: .title
            ).count
            #expect(counts[target] == expected, "Mismatch for filter \(target.rawValue)")
        }
    }

    @MainActor
    @Test("LibraryViewModel caches shelfItems and filter counts and invalidates on state change")
    func libraryViewModelCachingAndInvalidation() {
        let vm = LibraryViewModel(client: DaemonClient(allowMock: true))
        let e1 = makeEntry(id: "e1", title: "Alpha", pageCount: 10, lastReadPage: 0)
        let e2 = makeEntry(id: "e2", title: "Beta", pageCount: 10, lastReadPage: 5)
        vm.entries = [e1, e2]
        vm.collections = []
        vm.searchQuery = ""
        vm.filter = .all
        vm.sort = .title

        #expect(vm.shelfItems.count == 2)
        let shelfAfterFirst = vm.shelfRecomputeCount
        _ = vm.shelfItems
        _ = vm.shelfItems
        #expect(vm.shelfRecomputeCount == shelfAfterFirst)

        #expect(vm.count(for: .all) == 2)
        #expect(vm.count(for: .reading) == 1)
        #expect(vm.count(for: .unread) == 1)
        let countsAfterFirst = vm.filterCountsRecomputeCount
        _ = vm.count(for: .finished)
        #expect(vm.filterCountsRecomputeCount == countsAfterFirst)

        // Changing searchQuery invalidates shelfItems but NOT filter counts
        vm.searchQuery = "Beta"
        #expect(vm.shelfItems.count == 1)
        #expect(vm.shelfRecomputeCount == shelfAfterFirst + 1)
        _ = vm.count(for: .all)
        #expect(vm.filterCountsRecomputeCount == countsAfterFirst)

        // Changing entries invalidates both
        vm.entries = [e1]
        #expect(vm.count(for: .all) == 1)
        #expect(vm.filterCountsRecomputeCount == countsAfterFirst + 1)
        #expect(vm.shelfItems.isEmpty)
        #expect(vm.shelfRecomputeCount == shelfAfterFirst + 2)
    }

    @Test("L10n resolves zh-Hans and en strings from Bundle.module")
    func localizationResolution() {
        #expect(L10n.tr("tab.library", language: .zhHans) == "书库")
        #expect(L10n.tr("tab.library", language: .en) == "Library")
        #expect(L10n.tr("reader.mode.webtoon", language: .en) == "Webtoon")
    }

    @Test("CollectionSmartHelper sorts naturally, normalizes titles, suggests names, and clusters series")
    func collectionSmartHelperBasics() {
        let v10 = makeEntry(id: "v10", title: "少爺的時代 卷10.cbz", pageCount: 100)
        let v2 = makeEntry(id: "v2", title: "少爺的時代 卷2.cbz", pageCount: 100)
        let v1 = makeEntry(id: "v1", title: "少爺的時代 卷1.cbz", pageCount: 100)
        #expect(CollectionSmartHelper.naturalSort([v10, v2, v1]).map(\.id) == ["v1", "v2", "v10"])

        #expect(CollectionSmartHelper.normalizeSeriesTitle("海贼王 第01卷.cbz") == "海贼王")
        #expect(CollectionSmartHelper.normalizeSeriesTitle("[尾田荣一郎] One Piece Vol. 12.zip") == "One Piece")
        #expect(CollectionSmartHelper.normalizeSeriesTitle("【汉化】走路的人（全一卷）.pdf") == "走路的人")
        #expect(CollectionSmartHelper.normalizeSeriesTitle("Chainsaw Man Ch. 05") == "Chainsaw Man")
        #expect(CollectionSmartHelper.normalizeSeriesTitle("Dandadan - 03") == "Dandadan")

        #expect(CollectionSmartHelper.suggestCollectionTitle(for: [v1, v2, v10]) == "少爺的時代")

        let a = LibraryEntry(id: "a", path: "/Users/me/SeriesX/a.cbz", kind: "cbz", title: "Alpha_01", pageCount: 10, addedAt: "2026-01-01T00:00:00Z")
        let b = LibraryEntry(id: "b", path: "/Users/me/SeriesX/b.cbz", kind: "cbz", title: "Beta_02", pageCount: 10, addedAt: "2026-01-01T00:00:00Z")
        #expect(CollectionSmartHelper.suggestCollectionTitle(for: [a, b]) == "SeriesX")

        let genericA = LibraryEntry(id: "ga", path: "/Users/me/Downloads/ga.cbz", kind: "cbz", title: "Alpha_01", pageCount: 10, addedAt: "2026-01-01T00:00:00Z")
        let genericB = LibraryEntry(id: "gb", path: "/Users/me/Downloads/gb.cbz", kind: "cbz", title: "Beta_02", pageCount: 10, addedAt: "2026-01-01T00:00:00Z")
        #expect(CollectionSmartHelper.suggestCollectionTitle(for: [genericA, genericB]) == "Alpha")

        // Clustering excludes grouped entries and singletons
        let grouped = makeEntry(id: "g1", title: "少爺的時代 卷3.cbz", pageCount: 100)
        let solo = makeEntry(id: "solo", title: "孤本漫画 卷01", pageCount: 100)
        let op1 = makeEntry(id: "op1", title: "海贼王 Vol.1", pageCount: 100)
        let op2 = makeEntry(id: "op2", title: "海贼王 Vol.2", pageCount: 100)
        let col = LibraryCollection(id: "c1", title: "已有", entryIds: [grouped.id])
        let suggestions = CollectionSmartHelper.detectSeriesSuggestions(
            entries: [v10, v1, v2, grouped, solo, op2, op1],
            collections: [col]
        )
        #expect(suggestions.count == 2)
        #expect(suggestions[0].suggestedTitle == "少爺的時代")
        #expect(suggestions[0].entries.map(\.id) == ["v1", "v2", "v10"])
        #expect(suggestions[1].suggestedTitle == "海贼王")
        #expect(suggestions[1].entries.map(\.id) == ["op1", "op2"])

        let encoded = CollectionSmartHelper.encodeDraggedBookIds(["id1", "id2"])
        #expect(CollectionSmartHelper.decodeDraggedBookIds(encoded) == ["id1", "id2"])
        #expect(CollectionSmartHelper.decodeDraggedBookIds("plain text") == nil)

        #expect(CollectionSmartHelper.reorderedIds(["a", "b", "c", "d"], moving: "d", to: "b") == ["a", "d", "b", "c"])
        #expect(CollectionSmartHelper.reorderedIds(["a", "b", "c", "d"], moving: "a", to: "c") == ["b", "c", "a", "d"])
        #expect(CollectionSmartHelper.reorderedIds(["a", "b", "c"], moving: "b", to: "b") == ["a", "b", "c"])
        #expect(CollectionSmartHelper.reorderedIds(["a", "b", "c"], moving: "x", to: "b") == ["a", "b", "c"])
        #expect(CollectionSmartHelper.decodeDraggedCollectionVolumeId(CollectionSmartHelper.dragCollectionVolumePrefix + "vol-2") == "vol-2")
        #expect(CollectionSmartHelper.decodeDraggedCollectionVolumeId("purecomic-book-id:vol-2") == nil)
    }

    @Test("LibraryPrefsStore clamps gridCardWidth to 120...240 with default 168")
    func libraryPrefsGridCardWidthClamping() {
        let suiteName = "purecomic-library-prefs-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(LibraryPrefsStore.loadGridCardWidth(defaults: defaults) == 168)

        LibraryPrefsStore.saveGridCardWidth(80, defaults: defaults)
        #expect(LibraryPrefsStore.loadGridCardWidth(defaults: defaults) == 120)

        LibraryPrefsStore.saveGridCardWidth(500, defaults: defaults)
        #expect(LibraryPrefsStore.loadGridCardWidth(defaults: defaults) == 240)

        LibraryPrefsStore.saveGridCardWidth(192, defaults: defaults)
        #expect(LibraryPrefsStore.loadGridCardWidth(defaults: defaults) == 192)

        LibraryPrefsStore.saveGridCardWidth(.nan, defaults: defaults)
        #expect(LibraryPrefsStore.loadGridCardWidth(defaults: defaults) == 168)
    }

    @Test("LibraryStatsHelper formats reading durations in Chinese")
    func libraryStatsFormatReadDuration() {
        #expect(LibraryStatsHelper.formatReadDuration(0) == "不足 1 分钟")
        #expect(LibraryStatsHelper.formatReadDuration(59) == "不足 1 分钟")
        #expect(LibraryStatsHelper.formatReadDuration(60) == "1 分钟")
        #expect(LibraryStatsHelper.formatReadDuration(720) == "12 分钟")
        #expect(LibraryStatsHelper.formatReadDuration(7200) == "2 小时")
        #expect(LibraryStatsHelper.formatReadDuration(12300) == "3 小时 25 分")
    }

    @Test("LibraryStatsHelper computes basic stats, tag frequencies, and total duration")
    func libraryStatsComputeBasicStats() {
        let unread = makeEntry(id: "u", title: "Unread", pageCount: 10, lastReadPage: 0)
        let reading = makeEntry(id: "r", title: "Reading", pageCount: 10, lastReadPage: 4)
        let finished = makeEntry(id: "f", title: "Finished", pageCount: 10, lastReadPage: 9)
        let missing = makeEntry(id: "m", title: "Missing", pageCount: 10, lastReadPage: 3, missing: true)
        let col = LibraryCollection(id: "c1", title: "Series", entryIds: ["u", "f"], coverEntryId: nil)

        let starredIds: Set<String> = ["r", "f"]
        let tagsById: [String: [String]] = [
            "u": ["Sci-Fi", " Vol 2 ", ""],
            "r": ["Sci-Fi", "Sci-Fi", "Vol 10"],
            "f": ["Action", "Vol 10"],
            "m": ["Vol 2"]
        ]
        let secondsById: [String: UInt64] = [
            "u": 120,
            "r": 600,
            "f": 3600,
            "m": 30
        ]

        let stats = LibraryStatsHelper.computeBasicStats(
            entries: [unread, reading, finished, missing],
            collections: [col],
            starredOf: { starredIds.contains($0.id) },
            tagsOf: { tagsById[$0.id] ?? [] },
            readSecondsOf: { secondsById[$0.id] ?? 0 }
        )

        #expect(stats.totalBooks == 4)
        #expect(stats.collectionCount == 1)
        #expect(stats.finishedCount == 1)
        #expect(stats.readingCount == 1)
        #expect(stats.unreadCount == 1)
        #expect(stats.starredCount == 2)
        #expect(stats.totalReadSeconds == 4350)
        #expect(stats.allTags == [
            TagCount(tag: "Sci-Fi", count: 2),
            TagCount(tag: "Vol 2", count: 2),
            TagCount(tag: "Vol 10", count: 2),
            TagCount(tag: "Action", count: 1)
        ])
    }

    @Test("ShelfModel.isVolumeUnmounted distinguishes unmounted external drives from missing files")
    func volumeUnmountedDistinction() {
        let unmounted = makeEntry(
            id: "u1",
            title: "External Volume",
            path: "/Volumes/MangaSSD/book.cbz",
            missing: true,
            offlineReason: "volume_unmounted"
        )
        let normalMissing = makeEntry(
            id: "m1",
            title: "Deleted Book",
            missing: true,
            offlineReason: nil
        )
        let otherReason = makeEntry(
            id: "o1",
            title: "Other Missing",
            missing: true,
            offlineReason: "file_deleted"
        )
        let present = makeEntry(
            id: "p1",
            title: "Present Book",
            missing: false,
            offlineReason: "volume_unmounted"
        )

        #expect(ShelfModel.isVolumeUnmounted(unmounted) == true)
        #expect(ShelfModel.canOpen(unmounted) == false)
        #expect(ShelfModel.isVolumeUnmounted(normalMissing) == false)
        #expect(ShelfModel.isVolumeUnmounted(otherReason) == false)
        #expect(ShelfModel.isVolumeUnmounted(present) == false)
    }

    @Test("LibraryFilter.starred filters standalone books and collections and matches filter counts")
    func starredFilterAndCounts() {
        let starredBook = makeEntry(id: "s1", title: "Starred Solo", starred: true)
        let plainBook = makeEntry(id: "p1", title: "Plain Solo", starred: false)
        let colVolStarred = makeEntry(id: "cv1", title: "Col Vol 1", starred: true)
        let colVolPlain = makeEntry(id: "cv2", title: "Col Vol 2", starred: false)
        let unstarredColVol = makeEntry(id: "uv1", title: "Unstarred Vol 1", starred: false)

        let starredCol = LibraryCollection(id: "c_star", title: "Starred Series", entryIds: ["cv1", "cv2"])
        let plainCol = LibraryCollection(id: "c_plain", title: "Plain Series", entryIds: ["uv1"])

        let entries = [starredBook, plainBook, colVolStarred, colVolPlain, unstarredColVol]
        let collections = [starredCol, plainCol]

        #expect(LibraryFilter.allCases.prefix(3).map(\.self) == [.all, .starred, .reading])
        #expect(LibraryFilter.starred.label == "收藏")

        let starredShelf = ShelfModel.buildShelf(
            entries: entries,
            collections: collections,
            query: "",
            filter: .starred,
            sort: .title
        )
        #expect(starredShelf.map(\.id) == ["col:c_star", "book:s1"])

        let counts = ShelfModel.computeFilterCounts(entries: entries, collections: collections)
        #expect(counts[.starred] == 2)
        for target in LibraryFilter.allCases {
            let expected = ShelfModel.buildShelf(
                entries: entries,
                collections: collections,
                query: "",
                filter: target,
                sort: .title
            ).count
            #expect(counts[target] == expected, "Mismatch for filter \(target.rawValue)")
        }
    }

    @Test("ShelfModel.buildShelf filters books and collections by selectedTag case-insensitively")
    func selectedTagFiltering() {
        let b1 = makeEntry(id: "b1", title: "Akira", tags: ["Sci-Fi", "Classic"])
        let b2 = makeEntry(id: "b2", title: "Slam Dunk", tags: ["Sports"])
        let v1 = makeEntry(id: "v1", title: "Blame! 01", tags: ["sci-fi", "Cyberpunk"])
        let v2 = makeEntry(id: "v2", title: "Blame! 02", tags: [])
        let col = LibraryCollection(id: "c1", title: "Blame!", entryIds: ["v1", "v2"])

        let sciFi = ShelfModel.buildShelf(
            entries: [b1, b2, v1, v2],
            collections: [col],
            query: "",
            filter: .all,
            sort: .title,
            selectedTag: "SCI-FI"
        )
        #expect(sciFi.map(\.id) == ["book:b1", "col:c1"])

        let sports = ShelfModel.buildShelf(
            entries: [b1, b2, v1, v2],
            collections: [col],
            query: "",
            filter: .all,
            sort: .title,
            selectedTag: "  sports  "
        )
        #expect(sports.map(\.id) == ["book:b2"])

        let noTag = ShelfModel.buildShelf(
            entries: [b1, b2, v1, v2],
            collections: [col],
            query: "",
            filter: .all,
            sort: .title,
            selectedTag: nil
        )
        #expect(noTag.count == 3)
    }

    @Test("LibraryStatsHelper.computeBasicStats reads real LibraryEntry starred, tags, and readSeconds")
    func libraryStatsWithRealEntryFields() {
        let e1 = makeEntry(
            id: "e1",
            title: "Book 1",
            pageCount: 20,
            lastReadPage: 19,
            starred: true,
            tags: ["Sci-Fi", "Mecha"],
            readSeconds: 1800
        )
        let e2 = makeEntry(
            id: "e2",
            title: "Book 2",
            pageCount: 20,
            lastReadPage: 5,
            starred: false,
            tags: ["Sci-Fi", "Drama"],
            readSeconds: 600
        )
        let e3 = makeEntry(
            id: "e3",
            title: "Book 3",
            pageCount: 20,
            lastReadPage: 0,
            starred: true,
            tags: [],
            readSeconds: 0
        )
        let col = LibraryCollection(id: "c1", title: "Col", entryIds: ["e1", "e2"])

        let stats = LibraryStatsHelper.computeBasicStats(
            entries: [e1, e2, e3],
            collections: [col],
            starredOf: { $0.starred },
            tagsOf: { $0.tags },
            readSecondsOf: { $0.readSeconds }
        )

        #expect(stats.totalBooks == 3)
        #expect(stats.collectionCount == 1)
        #expect(stats.finishedCount == 1)
        #expect(stats.readingCount == 1)
        #expect(stats.unreadCount == 1)
        #expect(stats.starredCount == 2)
        #expect(stats.totalReadSeconds == 2400)
        #expect(LibraryStatsHelper.formatReadDuration(stats.totalReadSeconds) == "40 分钟")
        #expect(stats.allTags == [
            TagCount(tag: "Sci-Fi", count: 2),
            TagCount(tag: "Drama", count: 1),
            TagCount(tag: "Mecha", count: 1)
        ])
    }
}
