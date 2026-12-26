import AppKit
import DaemonClient
import Foundation
import Observation
import UniformTypeIdentifiers

public enum ImportModalPhase: Equatable, Sendable {
    case scanning
    case importing
    case success
    case warning
    case failure
}

public struct ImportModalState: Equatable, Sendable {
    public var id: UUID
    public var phase: ImportModalPhase
    public var title: String
    public var subtitle: String
    public var detail: String?
    public var completed: Int
    public var total: Int

    public init(
        id: UUID = UUID(),
        phase: ImportModalPhase,
        title: String,
        subtitle: String,
        detail: String? = nil,
        completed: Int = 0,
        total: Int = 1
    ) {
        self.id = id
        self.phase = phase
        self.title = title
        self.subtitle = subtitle
        self.detail = detail
        self.completed = completed
        self.total = total
    }

    public var isInProgress: Bool {
        phase == .scanning || phase == .importing
    }

    public var isIndeterminate: Bool {
        total <= 1 || phase == .scanning
    }

    public var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1.0, max(0.0, Double(completed) / Double(total)))
    }
}

public struct PendingExternalOpen: Identifiable, Sendable {
    public let id = UUID()
    public let path: String
    public var title: String {
        URL(fileURLWithPath: path).lastPathComponent
    }
}

public enum CollectionNameDialogMode: Identifiable, Sendable {
    case create(entryIds: [String])
    case rename(collectionId: String, currentTitle: String)

    public var id: String {
        switch self {
        case .create(let ids): return "create:\(ids.joined(separator: ","))"
        case .rename(let colId, _): return "rename:\(colId)"
        }
    }
}

@MainActor
@Observable
public final class LibraryViewModel {
    public let client: DaemonClient
    public var onOpenBook: ((_ entry: LibraryEntry?, _ sourcePath: String, _ title: String, _ jobId: String?) async -> Void)?
    public var onEnhanceBook: ((_ entry: LibraryEntry) -> Void)?
    public var onEnhanceBooks: (([LibraryEntry]) -> Void)?

    public var entries: [LibraryEntry] = [] {
        didSet {
            shelfCacheDirty = true
            filterCountsDirty = true
        }
    }
    public var collections: [LibraryCollection] = [] {
        didSet {
            shelfCacheDirty = true
            filterCountsDirty = true
        }
    }

    public var searchQuery: String = "" {
        didSet {
            shelfCacheDirty = true
        }
    }
    public var filter: LibraryFilter {
        didSet {
            LibraryPrefsStore.saveFilter(filter)
            shelfCacheDirty = true
        }
    }
    public var sort: LibrarySort {
        didSet {
            LibraryPrefsStore.saveSort(sort)
            shelfCacheDirty = true
        }
    }
    public var viewMode: LibraryViewMode {
        didSet { LibraryPrefsStore.saveViewMode(viewMode) }
    }

    public var openedCollectionId: String?
    public var isSelectionMode: Bool = false
    public var selectedEntryIds: Set<String> = []

    public var isLoading: Bool = false
    public var isSyncingWatchFolders: Bool = false
    public var watchFolders: [String] {
        didSet { LibraryPrefsStore.saveWatchFolders(watchFolders) }
    }

    public var scanPreview: LibraryScanPreview?
    public var showWatchFoldersSheet: Bool = false
    public var collectionNameDialog: CollectionNameDialogMode?
    public var pendingExternalOpen: PendingExternalOpen?

    public var bannerMessage: String?
    public var errorMessage: String?
    public var importModal: ImportModalState?

    public var isImportingBatch: Bool {
        importModal?.isInProgress == true
    }

    private var importDismissTask: Task<Void, Never>?
    private var importCancelled = false
    @ObservationIgnored private var cachedShelfItems: [ShelfItem] = []
    @ObservationIgnored private var shelfCacheDirty: Bool = true
    @ObservationIgnored private var cachedFilterCounts: [LibraryFilter: Int] = [:]
    @ObservationIgnored private var filterCountsDirty: Bool = true
    @ObservationIgnored internal var shelfRecomputeCount: Int = 0
    @ObservationIgnored internal var filterCountsRecomputeCount: Int = 0

    public init(client: DaemonClient) {
        self.client = client
        self.filter = LibraryPrefsStore.loadFilter()
        self.sort = LibraryPrefsStore.loadSort()
        self.viewMode = LibraryPrefsStore.loadViewMode()
        self.watchFolders = LibraryPrefsStore.loadWatchFolders()
    }

    public var shelfItems: [ShelfItem] {
        // Register Observation dependencies on all cache inputs.
        let _ = (entries, collections, searchQuery, filter, sort)
        if shelfCacheDirty {
            cachedShelfItems = ShelfModel.buildShelf(
                entries: entries,
                collections: collections,
                query: searchQuery,
                filter: filter,
                sort: sort
            )
            shelfCacheDirty = false
            shelfRecomputeCount += 1
        }
        return cachedShelfItems
    }

    public func count(for targetFilter: LibraryFilter) -> Int {
        // Register Observation dependencies on count inputs.
        let _ = (entries, collections)
        if filterCountsDirty {
            cachedFilterCounts = ShelfModel.computeFilterCounts(
                entries: entries,
                collections: collections
            )
            filterCountsDirty = false
            filterCountsRecomputeCount += 1
        }
        return cachedFilterCounts[targetFilter] ?? 0
    }

    public var openedCollection: (collection: LibraryCollection, volumes: [LibraryEntry])? {
        guard let colId = openedCollectionId,
              let col = collections.first(where: { $0.id == colId }) else {
            return nil
        }
        let byId = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let vols = col.entryIds.compactMap { byId[$0] }
        return (col, vols)
    }

    public func loadLibrary() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let index = try await client.listLibrary()
            entries = index.entries
            collections = index.collections
            if let colId = openedCollectionId, !collections.contains(where: { $0.id == colId }) {
                openedCollectionId = nil
            }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func importFilesOrFolders() async {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "选择漫画文件（CBZ / CBR / CB7 / PDF / EPUB / MOBI）或图片文件夹"

        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        await importURLs(panel.urls)
    }

    public func dismissImportModal() {
        importDismissTask?.cancel()
        importDismissTask = nil
        importModal = nil
    }

    private func scheduleImportModalAutoDismiss(id: UUID, seconds: Double) {
        importDismissTask?.cancel()
        importDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.importModal?.id == id else { return }
            self.importModal = nil
        }
    }

    public func scanDirectory() async {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "选择要扫描漫画的根目录"

        guard panel.runModal() == .OK, let url = panel.url else { return }

        importDismissTask?.cancel()
        let modalId = UUID()
        importModal = ImportModalState(
            id: modalId,
            phase: .scanning,
            title: "正在扫描目录…",
            subtitle: url.lastPathComponent,
            detail: "正在检索支持的漫画文件与文件夹…",
            completed: 0,
            total: 0
        )

        do {
            let preview = try await client.previewLibraryScan(root: url.path)
            if preview.candidates.isEmpty {
                importModal = ImportModalState(
                    id: modalId,
                    phase: .warning,
                    title: "未发现可导入漫画",
                    subtitle: url.lastPathComponent,
                    detail: "该目录下没有支持的漫画文件或图片文件夹",
                    completed: 0,
                    total: 0
                )
                scheduleImportModalAutoDismiss(id: modalId, seconds: 2.2)
            } else {
                importModal = nil
                scanPreview = preview
            }
            errorMessage = nil
        } catch {
            importModal = ImportModalState(
                id: modalId,
                phase: .failure,
                title: "扫描目录失败",
                subtitle: url.lastPathComponent,
                detail: error.localizedDescription,
                completed: 0,
                total: 0
            )
        }
    }

    public func confirmScanImport(paths: [String]) async {
        scanPreview = nil
        guard !paths.isEmpty else { return }
        await runBatchImport(paths: paths)
    }

    public func handleDrop(providers: [NSItemProvider]) -> Bool {
        let typeId = UTType.fileURL.identifier
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(typeId) }
        guard !matching.isEmpty else { return false }

        Task { @MainActor [weak self] in
            guard let self else { return }
            var urls: [URL] = []
            for provider in matching {
                if let url = await Self.loadFileURL(from: provider) {
                    urls.append(url)
                }
            }
            if !urls.isEmpty {
                await self.importURLs(urls)
            }
        }
        return true
    }

    private static func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                var resolved: URL?
                if let data = item as? Data {
                    resolved = URL(dataRepresentation: data, relativeTo: nil)
                } else if let url = item as? URL {
                    resolved = url
                } else if let str = item as? String {
                    resolved = URL(string: str) ?? URL(fileURLWithPath: str)
                }
                continuation.resume(returning: resolved)
            }
        }
    }

    private func importURLs(_ urls: [URL]) async {
        await runBatchImport(paths: urls.map(\.path))
    }

    public func cancelBatchImport() {
        importCancelled = true
    }

    private func runBatchImport(paths: [String]) async {
        guard !paths.isEmpty else { return }
        importDismissTask?.cancel()
        importCancelled = false
        let modalId = UUID()
        let total = paths.count
        let firstName = URL(fileURLWithPath: paths[0]).lastPathComponent

        importModal = ImportModalState(
            id: modalId,
            phase: .importing,
            title: total == 1 ? "正在导入漫画…" : "正在批量导入…",
            subtitle: firstName,
            detail: total == 1 ? "正在解析页数与生成封面…" : "第 1 / \(total) 本 · 正在解析封面与页数…",
            completed: 0,
            total: total
        )

        var importedEntries: [LibraryEntry] = []
        var zeroPageNames: [String] = []
        var failures: [(String, String)] = []

        for (idx, path) in paths.enumerated() {
            if importCancelled || Task.isCancelled {
                break
            }
            let name = URL(fileURLWithPath: path).lastPathComponent
            importModal = ImportModalState(
                id: modalId,
                phase: .importing,
                title: total == 1 ? "正在导入漫画…" : "正在批量导入…",
                subtitle: name,
                detail: total == 1 ? "正在解析页数与生成封面…" : "第 \(idx + 1) / \(total) 本 · 正在解析封面与页数…",
                completed: idx,
                total: total
            )

            do {
                let entry = try await client.addLibraryPath(path)
                importedEntries.append(entry)
                if entry.pageCount == 0 {
                    zeroPageNames.append(entry.title)
                }
            } catch {
                failures.append((name, error.localizedDescription))
            }

            importModal?.completed = idx + 1
        }

        await loadLibrary()

        if importCancelled {
            importModal = ImportModalState(
                id: modalId,
                phase: .warning,
                title: "已取消导入",
                subtitle: "已导入 \(importedEntries.count) / \(total) 本",
                detail: failures.isEmpty ? "剩余项目已停止导入" : "失败 \(failures.count) 个",
                completed: importedEntries.count + failures.count,
                total: total
            )
            return
        }

        if total == 1 {
            if let entry = importedEntries.first {
                if entry.pageCount > 0 {
                    importModal = ImportModalState(
                        id: modalId,
                        phase: .success,
                        title: "导入完成",
                        subtitle: entry.title,
                        detail: "\(entry.kind.uppercased()) · 共 \(entry.pageCount) 页",
                        completed: 1,
                        total: 1
                    )
                    scheduleImportModalAutoDismiss(id: modalId, seconds: 1.35)
                } else {
                    importModal = ImportModalState(
                        id: modalId,
                        phase: .warning,
                        title: "已入库但无法读取页数",
                        subtitle: entry.title,
                        detail: "该文件可能已损坏或不完整（0 页），建议检查原文件",
                        completed: 1,
                        total: 1
                    )
                }
            } else if let fail = failures.first {
                importModal = ImportModalState(
                    id: modalId,
                    phase: .failure,
                    title: "导入失败",
                    subtitle: fail.0,
                    detail: fail.1,
                    completed: 1,
                    total: 1
                )
            }
        } else {
            if failures.isEmpty && zeroPageNames.isEmpty {
                importModal = ImportModalState(
                    id: modalId,
                    phase: .success,
                    title: "导入完成",
                    subtitle: "成功导入 \(importedEntries.count) 本漫画",
                    detail: nil,
                    completed: total,
                    total: total
                )
                scheduleImportModalAutoDismiss(id: modalId, seconds: 1.5)
            } else if !importedEntries.isEmpty {
                let validCount = importedEntries.count - zeroPageNames.count
                var parts: [String] = []
                if validCount > 0 { parts.append("成功 \(validCount) 本") }
                if !zeroPageNames.isEmpty { parts.append("疑似损坏 \(zeroPageNames.count) 本") }
                if !failures.isEmpty { parts.append("失败 \(failures.count) 个") }
                let detailText: String? = if let z = zeroPageNames.first {
                    "「\(z)」无法读取页数（0 页），可能已损坏"
                } else if let f = failures.first {
                    "\(f.0)：\(f.1)"
                } else {
                    nil
                }
                importModal = ImportModalState(
                    id: modalId,
                    phase: .warning,
                    title: "部分导入存在异常",
                    subtitle: parts.joined(separator: " · "),
                    detail: detailText,
                    completed: total,
                    total: total
                )
            } else {
                importModal = ImportModalState(
                    id: modalId,
                    phase: .failure,
                    title: "导入失败",
                    subtitle: "\(failures.count) 个文件无法导入",
                    detail: failures.first?.1,
                    completed: total,
                    total: total
                )
            }
        }
    }

    // MARK: - Watch Folders

    public func addWatchFolder() async {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "添加书库扫描目录"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.path
        if !watchFolders.contains(path) {
            watchFolders.append(path)
            await syncWatchFolders()
        }
    }

    public func removeWatchFolder(_ path: String) {
        watchFolders.removeAll { $0 == path }
    }

    public func syncWatchFolders() async {
        guard !watchFolders.isEmpty, !isSyncingWatchFolders else { return }
        isSyncingWatchFolders = true
        defer { isSyncingWatchFolders = false }

        var newPaths: [String] = []
        for root in watchFolders {
            if let preview = try? await client.previewLibraryScan(root: root) {
                for cand in preview.candidates where !cand.alreadyInLibrary {
                    newPaths.append(cand.path)
                }
            }
        }

        if !newPaths.isEmpty {
            do {
                let res = try await client.importLibraryPaths(newPaths)
                bannerMessage = "扫描目录同步：\(res.message)"
                await loadLibrary()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Book & Collection Actions

    public var selectableEntryIds: [String] {
        shelfItems.compactMap {
            if case .book(let e) = $0 { return e.id }
            return nil
        }
    }

    public func selectAllVisible() {
        selectedEntryIds = Set(selectableEntryIds)
    }

    public func clearSelection() {
        selectedEntryIds.removeAll()
    }

    public func openBook(_ entry: LibraryEntry) async {
        if !entry.missing && entry.pageCount == 0 {
            importDismissTask?.cancel()
            importModal = ImportModalState(
                phase: .warning,
                title: "无法打开此漫画",
                subtitle: entry.title,
                detail: "该文件未能解析出图片页（0 页），压缩包可能已损坏或不完整，建议在 Finder 中检查或从书库移除",
                completed: 1,
                total: 1
            )
            return
        }
        let source = (!entry.missing ? entry.path : (entry.outputPath ?? entry.path))
        await onOpenBook?(entry, source, entry.title, entry.jobId)
    }

    public func removeEntry(_ entry: LibraryEntry) async {
        do {
            try await client.removeLibraryEntry(id: entry.id)
            selectedEntryIds.remove(entry.id)
            bannerMessage = "已移出书库：\(entry.title)"
            await loadLibrary()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func removeEntries(_ ids: [String]) async {
        guard !ids.isEmpty else { return }
        var removed = 0
        for id in ids {
            do {
                try await client.removeLibraryEntry(id: id)
                removed += 1
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        selectedEntryIds.removeAll()
        isSelectionMode = false
        await loadLibrary()
        if removed > 0 {
            bannerMessage = "已移出 \(removed) 本漫画"
        }
    }

    public func createCollection(title: String, entryIds: [String]) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !entryIds.isEmpty else { return }
        do {
            _ = try await client.createLibraryCollection(title: trimmed, entryIds: entryIds)
            isSelectionMode = false
            selectedEntryIds.removeAll()
            bannerMessage = "已创建合集「\(trimmed)」"
            await loadLibrary()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func addEntries(_ entryIds: [String], toCollection collectionId: String) async {
        guard !entryIds.isEmpty else { return }
        do {
            try await client.addLibraryCollectionEntries(id: collectionId, entryIds: entryIds)
            isSelectionMode = false
            selectedEntryIds.removeAll()
            let title = collections.first(where: { $0.id == collectionId })?.title ?? "合集"
            bannerMessage = "已加入「\(title)」"
            await loadLibrary()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func reorderEntries(inCollection collectionId: String, fromOffsets: IndexSet, toOffset: Int) async {
        guard let colIdx = collections.firstIndex(where: { $0.id == collectionId }) else { return }
        let plan = ShelfModel.computeCollectionReorder(
            ids: collections[colIdx].entryIds,
            fromOffsets: fromOffsets,
            toOffset: toOffset
        )
        guard !plan.steps.isEmpty else { return }
        let col = collections[colIdx]
        collections[colIdx] = LibraryCollection(
            id: col.id,
            title: col.title,
            entryIds: plan.updated,
            coverEntryId: col.coverEntryId
        )
        do {
            for step in plan.steps {
                try await client.moveLibraryCollectionEntry(
                    id: collectionId,
                    entryId: step.entryId,
                    delta: step.delta
                )
            }
            await loadLibrary()
        } catch {
            errorMessage = error.localizedDescription
            await loadLibrary()
        }
    }

    public func removeEntry(_ entryId: String, fromCollection collectionId: String) async {
        do {
            try await client.removeLibraryCollectionEntry(id: collectionId, entryId: entryId)
            await loadLibrary()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func moveEntry(_ entryId: String, inCollection collectionId: String, delta: Int32) async {
        do {
            try await client.moveLibraryCollectionEntry(id: collectionId, entryId: entryId, delta: delta)
            await loadLibrary()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func renameCollection(id: String, title: String) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try await client.renameLibraryCollection(id: id, title: trimmed)
            await loadLibrary()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func dissolveCollection(id: String) async {
        do {
            try await client.dissolveLibraryCollection(id: id)
            if openedCollectionId == id {
                openedCollectionId = nil
            }
            bannerMessage = "已解散合集"
            await loadLibrary()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            let parent = url.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: parent.path) {
                NSWorkspace.shared.open(parent)
            } else {
                errorMessage = "文件与所在目录均不存在"
            }
        }
    }

    public func toggleSelection(_ entryId: String) {
        if selectedEntryIds.contains(entryId) {
            selectedEntryIds.remove(entryId)
        } else {
            selectedEntryIds.insert(entryId)
        }
    }

    // MARK: - External Finder Open

    public func handleExternalOpen(urls: [URL]) async {
        guard let first = urls.first else { return }
        do {
            let normalized = try await client.validateExternalOpenPath(first.path)
            if entries.isEmpty {
                await loadLibrary()
            }
            if let existing = entries.first(where: { $0.path == normalized }) {
                await openBook(existing)
            } else {
                pendingExternalOpen = PendingExternalOpen(path: normalized)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func confirmExternalImportAndOpen(_ item: PendingExternalOpen) async {
        pendingExternalOpen = nil
        importDismissTask?.cancel()
        let modalId = UUID()
        importModal = ImportModalState(
            id: modalId,
            phase: .importing,
            title: "正在导入漫画…",
            subtitle: item.title,
            detail: "正在解析页数与生成封面…",
            completed: 0,
            total: 1
        )
        do {
            let entry = try await client.addLibraryPath(item.path)
            await loadLibrary()
            importModal = nil
            await openBook(entry)
        } catch {
            importModal = ImportModalState(
                id: modalId,
                phase: .failure,
                title: "导入失败",
                subtitle: item.title,
                detail: error.localizedDescription,
                completed: 1,
                total: 1
            )
        }
    }

    public func confirmExternalTempOpen(_ item: PendingExternalOpen) async {
        pendingExternalOpen = nil
        await onOpenBook?(nil, item.path, item.title, nil)
    }
}
