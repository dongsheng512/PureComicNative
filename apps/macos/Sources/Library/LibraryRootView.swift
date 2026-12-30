import DaemonClient
import DesignSystem
import SwiftUI
import UniformTypeIdentifiers

public struct LibraryShelfView: View {
    @Bindable var vm: LibraryViewModel
    private let topBarInset: CGFloat

    @State private var isDropTargeted = false
    @State private var showBatchRemoveConfirm = false

    private var gridColumns: [GridItem] {
        [
            GridItem(
                .adaptive(minimum: vm.gridCardWidth, maximum: vm.gridCardWidth),
                spacing: AppDesign.cardSpacing,
                alignment: .top
            )
        ]
    }

    public init(vm: LibraryViewModel, topBarInset: CGFloat = 0) {
        self.vm = vm
        self.topBarInset = topBarInset
    }

    public var body: some View {
        VStack(spacing: 0) {
            if let opened = vm.openedCollection {
                CollectionDetailView(collection: opened.collection, volumes: opened.volumes, vm: vm)
                    .padding(.top, topBarInset)
            } else {
                contentArea
            }
        }
        .adaptiveTopScrollEdgeEffect()
        .overlay(alignment: .bottom) {
            VStack(spacing: 10) {
                toastOverlay
                if vm.isSelectionMode && vm.openedCollection == nil {
                    floatingSelectionBar
                        .padding(.bottom, 18)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: vm.isSelectionMode)
        .onKeyPress(.escape) {
            guard vm.isSelectionMode else { return .ignored }
            vm.exitSelectionMode()
            return .handled
        }
        .task(id: vm.bannerMessage) {
            guard vm.bannerMessage != nil else { return }
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                vm.bannerMessage = nil
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .background(Color.accentColor.opacity(0.08))
                    .overlay {
                        VStack(spacing: 8) {
                            Image(systemName: "arrow.down.doc.fill")
                                .font(.largeTitle)
                            Text("松开以导入漫画或文件夹")
                                .font(.headline)
                        }
                        .foregroundStyle(Color.accentColor)
                    }
                    .padding(16)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            vm.handleDrop(providers: providers)
        }
        .overlay {
            if let modal = vm.importModal {
                ImportProgressModalView(
                    state: modal,
                    onDismiss: { vm.dismissImportModal() },
                    onCancel: { vm.cancelBatchImport() }
                )
                .transition(.opacity)
            }
        }
        .animation(.spring(response: 0.30, dampingFraction: 0.86), value: vm.importModal)
        .sheet(item: $vm.scanPreview) { preview in
            ScanPreviewSheet(
                preview: preview,
                onConfirm: { paths, collectionTitle in
                    Task { await vm.confirmScanImport(paths: paths, collectionTitle: collectionTitle) }
                },
                onCancel: {
                    vm.scanPreview = nil
                }
            )
        }
        .sheet(isPresented: $vm.showWatchFoldersSheet) {
            WatchFoldersSheet(vm: vm) {
                vm.showWatchFoldersSheet = false
            }
        }
        .sheet(isPresented: $vm.showSmartOrganizeSheet) {
            SmartCollectionSuggestionsSheet(
                suggestions: CollectionSmartHelper.detectSeriesSuggestions(
                    entries: vm.entries,
                    collections: vm.collections
                ),
                onCreate: { items in
                    vm.showSmartOrganizeSheet = false
                    Task { await vm.createCollectionsBatch(items) }
                },
                onCancel: {
                    vm.showSmartOrganizeSheet = false
                }
            )
        }
        .sheet(item: $vm.editingTagsEntry) { entry in
            BookTagsEditorSheet(
                entry: entry,
                existingLibraryTags: vm.readingStats.allTags,
                onSave: { tags in
                    vm.editingTagsEntry = nil
                    Task { await vm.updateTags(for: entry, tags: tags) }
                },
                onCancel: {
                    vm.editingTagsEntry = nil
                }
            )
        }
        .sheet(isPresented: $vm.showStatsSheet) {
            LibraryStatsSheet(
                stats: vm.readingStats,
                selectedTag: vm.selectedTag,
                onSelectTag: { tag in
                    vm.selectedTag = tag
                    vm.showStatsSheet = false
                },
                onClose: {
                    vm.showStatsSheet = false
                }
            )
        }
        .sheet(item: $vm.collectionNameDialog) { mode in
            let dialogEntries: [LibraryEntry] = {
                switch mode {
                case .create(let ids):
                    return vm.orderedEntries(for: ids)
                case .rename:
                    return []
                }
            }()
            CollectionNameSheet(
                mode: mode,
                entries: dialogEntries,
                onSubmit: { title, orderedIds, coverEntryId in
                    vm.collectionNameDialog = nil
                    Task {
                        switch mode {
                        case .create(let ids):
                            let finalIds = orderedIds.isEmpty ? vm.orderedEntries(for: ids).map(\.id) : orderedIds
                            await vm.createCollection(title: title, entryIds: finalIds, coverEntryId: coverEntryId)
                        case .rename(let colId, _):
                            await vm.renameCollection(id: colId, title: title)
                        }
                    }
                },
                onCancel: {
                    vm.collectionNameDialog = nil
                }
            )
        }
        .alert(
            "解散合集",
            isPresented: Binding(
                get: { vm.pendingDissolveCollection != nil },
                set: { if !$0 { vm.pendingDissolveCollection = nil } }
            ),
            presenting: vm.pendingDissolveCollection
        ) { col in
            Button("解散合集", role: .destructive) {
                vm.pendingDissolveCollection = nil
                Task { await vm.dissolveCollection(id: col.id) }
            }
            Button("取消", role: .cancel) {
                vm.pendingDissolveCollection = nil
            }
        } message: { col in
            Text("确定解散「\(col.title)」？这仅解除分组关系，不会删除任何漫画记录或本地文件。")
        }
        .alert(item: $vm.pendingExternalOpen) { item in
            Alert(
                title: Text("打开外部漫画"),
                message: Text("「\(item.title)」尚未加入书库，是否先入库再打开？"),
                primaryButton: .default(Text("加入书库并打开")) {
                    Task { await vm.confirmExternalImportAndOpen(item) }
                },
                secondaryButton: .cancel(Text("仅临时打开")) {
                    Task { await vm.confirmExternalTempOpen(item) }
                }
            )
        }
        .alert("移出所选漫画", isPresented: $showBatchRemoveConfirm) {
            Button("移出书库", role: .destructive) {
                let ids = Array(vm.selectedEntryIds)
                Task { await vm.removeEntries(ids) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("确定将所选的 \(vm.selectedEntryIds.count) 本漫画从书库移出？这不会删除本地原文件。")
        }
    }

    private var floatingSelectionBar: some View {
        let allVisible = vm.selectableEntryIds
        let allSelected = !allVisible.isEmpty && allVisible.allSatisfy { vm.selectedEntryIds.contains($0) }

        return AdaptiveGlassContainer(spacing: 8) {
            HStack(spacing: 10) {
                Text("已选 \(vm.selectedEntryIds.count) 本")
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()

                if !allVisible.isEmpty {
                    Button(allSelected ? "取消全选" : "全选") {
                        if allSelected {
                            vm.clearSelection()
                        } else {
                            vm.selectAllVisible()
                        }
                    }
                    .controlSize(.small)
                }

                Divider()
                    .frame(height: 16)

                if !vm.collections.isEmpty {
                    Menu("加入合集") {
                        ForEach(vm.collections) { col in
                            Button(col.title) {
                                let ids = Array(vm.selectedEntryIds)
                                Task { await vm.addEntries(ids, toCollection: col.id) }
                            }
                        }
                    }
                    .controlSize(.small)
                    .disabled(vm.selectedEntryIds.isEmpty)
                }

                Button("新建合集 (\(vm.selectedEntryIds.count))") {
                    vm.openCreateCollectionDialog(for: Array(vm.selectedEntryIds))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(vm.selectedEntryIds.isEmpty)

                Button("批量增强") {
                    let selected = vm.entries.filter {
                        vm.selectedEntryIds.contains($0.id) && !$0.missing && $0.pageCount > 0
                    }
                    guard !selected.isEmpty else { return }
                    vm.exitSelectionMode()
                    vm.onEnhanceBooks?(selected)
                }
                .controlSize(.small)
                .disabled(vm.selectedEntryIds.isEmpty)

                Button("移除", role: .destructive) {
                    showBatchRemoveConfirm = true
                }
                .controlSize(.small)
                .disabled(vm.selectedEntryIds.isEmpty)

                Button("完成") {
                    vm.exitSelectionMode()
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .adaptiveGlassCapsule(interactive: true)
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
            )
            .adaptiveGlassFallbackShadow(color: .black.opacity(0.16), radius: 14, y: 4)
        }
        .padding(.horizontal, AppDesign.shelfHorizontalPadding)
    }

    @ViewBuilder
    private var toastOverlay: some View {
        let bottomPad: CGFloat = (vm.isSelectionMode && vm.openedCollection == nil) ? 0 : 22
        if let err = vm.errorMessage {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(err)
                    .font(.callout)
                    .lineLimit(2)
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        vm.errorMessage = nil
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .adaptiveGlassCapsule(interactive: true, tint: Color.red.opacity(0.22))
            .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
            .padding(.bottom, bottomPad)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let msg = vm.bannerMessage {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(msg)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        vm.bannerMessage = nil
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .adaptiveGlassCapsule(interactive: true, tint: Color.green.opacity(0.18))
            .shadow(color: .black.opacity(0.16), radius: 12, y: 4)
            .padding(.bottom, bottomPad)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private func activeTagBanner(_ tag: String) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "tag.fill")
                    .font(.caption2)
                Text(tag)
                    .font(.caption.weight(.semibold))
                Button {
                    vm.selectedTag = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("清除标签筛选")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.accentColor.opacity(0.14), in: Capsule())
            .foregroundStyle(Color.accentColor)

            Spacer()
        }
        .padding(.horizontal, AppDesign.shelfHorizontalPadding)
    }

    @ViewBuilder
    private var contentArea: some View {
        let items = vm.shelfItems
        if vm.isLoading && vm.entries.isEmpty {
            ProgressView("正在加载书库...")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if items.isEmpty {
            VStack(spacing: 0) {
                if let activeTag = vm.selectedTag, !activeTag.isEmpty {
                    activeTagBanner(activeTag)
                        .padding(.top, topBarInset + 6)
                }
                ContentUnavailableView {
                    Label(
                        vm.entries.isEmpty ? "书库还是空的" : "没有匹配的漫画",
                        systemImage: "books.vertical"
                    )
                } description: {
                    Text(
                        vm.entries.isEmpty
                            ? "拖拽漫画文件/文件夹到窗口，或直接点击下方导入"
                            : "尝试清空搜索词或切换筛选条件"
                    )
                } actions: {
                    if vm.entries.isEmpty {
                        HStack(spacing: 12) {
                            Button("导入漫画…") {
                                Task { await vm.importFilesOrFolders() }
                            }
                            .buttonStyle(.borderedProminent)

                            Button("扫描文件夹…") {
                                Task { await vm.scanDirectory() }
                            }
                        }
                    } else if vm.selectedTag != nil {
                        Button("清除标签筛选") {
                            vm.selectedTag = nil
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if vm.viewMode == .grid {
            ScrollView {
                VStack(spacing: 0) {
                    if let activeTag = vm.selectedTag, !activeTag.isEmpty {
                        activeTagBanner(activeTag)
                            .padding(.top, topBarInset + 6)
                            .padding(.bottom, 10)
                    }
                    LazyVGrid(columns: gridColumns, spacing: AppDesign.cardSpacing) {
                        ForEach(items) { item in
                            switch item {
                            case .book(let entry):
                                BookCardView(
                                    entry: entry,
                                    collections: vm.collections,
                                    isSelectionMode: vm.isSelectionMode,
                                    isSelected: vm.selectedEntryIds.contains(entry.id),
                                    draggedSelectionIds: Array(vm.selectedEntryIds),
                                    onOpen: { Task { await vm.openBook(entry) } },
                                    onEnhance: { vm.onEnhanceBook?(entry) },
                                    onToggleStar: { Task { await vm.toggleStar(entry) } },
                                    onEditTags: { vm.editingTagsEntry = entry },
                                    onSelectWithModifiers: { cmd, shift in
                                        vm.selectWithModifiers(entryId: entry.id, command: cmd, shift: shift)
                                    },
                                    onRevealInFinder: { vm.revealInFinder(path: entry.path) },
                                    onCreateCollection: {
                                        vm.openCreateCollectionDialog(for: [entry.id])
                                    },
                                    onAddToCollection: { colId in
                                        Task { await vm.addEntries([entry.id], toCollection: colId) }
                                    },
                                    onDropToCreateCollection: { ids in
                                        vm.openCreateCollectionDialog(for: ids)
                                    },
                                    onRemove: { Task { await vm.removeEntry(entry) } }
                                )
                            case .collection(let col, let vols):
                                CollectionCardView(
                                    collection: col,
                                    volumes: vols,
                                    onOpenCollection: { vm.openedCollectionId = col.id },
                                    onContinueReading: {
                                        if let target = ShelfModel.continueVolume(volumes: vols) {
                                            Task { await vm.openBook(target) }
                                        }
                                    },
                                    onRename: {
                                        vm.collectionNameDialog = .rename(collectionId: col.id, currentTitle: col.title)
                                    },
                                    onDissolve: { vm.pendingDissolveCollection = col },
                                    onDropBooks: { ids in
                                        Task { await vm.addEntries(ids, toCollection: col.id) }
                                    }
                                )
                            }
                        }
                    }
                    .padding(.horizontal, AppDesign.shelfHorizontalPadding)
                    .padding(.top, (vm.selectedTag?.isEmpty == false) ? 0 : (topBarInset + 6))
                    .padding(.bottom, vm.isSelectionMode ? 88 : 20)
                }
            }
        } else {
            VStack(spacing: 0) {
                Color.clear
                    .frame(height: topBarInset)

                if let activeTag = vm.selectedTag, !activeTag.isEmpty {
                    activeTagBanner(activeTag)
                        .padding(.vertical, 6)
                }

                let bookItems: [LibraryEntry] = items.compactMap {
                    if case .book(let e) = $0 { return e }
                    return nil
                }
                let colItems: [(collection: LibraryCollection, volumes: [LibraryEntry])] = items.compactMap {
                    if case .collection(let c, let v) = $0 { return (c, v) }
                    return nil
                }
                LibraryTableView(
                    entries: bookItems,
                    collectionItems: colItems,
                    collections: vm.collections,
                    isSelectionMode: vm.isSelectionMode,
                    selectedEntryIds: vm.selectedEntryIds,
                    onOpenBook: { entry in Task { await vm.openBook(entry) } },
                    onEnhanceBook: { entry in vm.onEnhanceBook?(entry) },
                    onToggleStar: { entry in Task { await vm.toggleStar(entry) } },
                    onEditTags: { entry in vm.editingTagsEntry = entry },
                    onToggleSelect: { id in vm.toggleSelection(id) },
                    onOpenCollection: { col in vm.openedCollectionId = col.id },
                    onRevealInFinder: { path in vm.revealInFinder(path: path) },
                    onCreateCollection: { ids in vm.openCreateCollectionDialog(for: ids) },
                    onAddToCollection: { entryId, colId in
                        Task { await vm.addEntries([entryId], toCollection: colId) }
                    },
                    onRemoveEntry: { entry in Task { await vm.removeEntry(entry) } }
                )
            }
        }
    }
}

public struct LibraryRootView: View {
    @Bindable var vm: LibraryViewModel
    @Binding var appearance: AppAppearance

    public init(vm: LibraryViewModel, appearance: Binding<AppAppearance>) {
        self.vm = vm
        self._appearance = appearance
    }

    public var body: some View {
        LibraryShelfView(vm: vm)
    }
}
