import DaemonClient
import DesignSystem
import SwiftUI
import UniformTypeIdentifiers

public struct LibraryShelfView: View {
    @Bindable var vm: LibraryViewModel
    private let topBarInset: CGFloat

    @State private var isDropTargeted = false
    @State private var showBatchRemoveConfirm = false

    private let gridColumns = [
        GridItem(
            .adaptive(minimum: AppDesign.gridMinCardWidth, maximum: AppDesign.gridMaxCardWidth),
            spacing: AppDesign.cardSpacing,
            alignment: .top
        )
    ]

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
            toastOverlay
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
                onConfirm: { paths in
                    Task { await vm.confirmScanImport(paths: paths) }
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
        .sheet(item: $vm.collectionNameDialog) { mode in
            CollectionNameSheet(
                mode: mode,
                onSubmit: { title in
                    vm.collectionNameDialog = nil
                    Task {
                        switch mode {
                        case .create(let ids):
                            await vm.createCollection(title: title, entryIds: ids)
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

    private var selectionContextBar: some View {
        let allVisible = vm.selectableEntryIds
        let allSelected = !allVisible.isEmpty && allVisible.allSatisfy { vm.selectedEntryIds.contains($0) }

        return HStack(spacing: 10) {
            Text("已选 \(vm.selectedEntryIds.count) 本")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)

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

            Spacer()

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
                vm.collectionNameDialog = .create(entryIds: Array(vm.selectedEntryIds))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(vm.selectedEntryIds.isEmpty)

            Button("批量增强") {
                let selected = vm.entries.filter {
                    vm.selectedEntryIds.contains($0.id) && !$0.missing && $0.pageCount > 0
                }
                guard !selected.isEmpty else { return }
                vm.isSelectionMode = false
                vm.selectedEntryIds.removeAll()
                vm.onEnhanceBooks?(selected)
            }
            .controlSize(.small)
            .disabled(vm.selectedEntryIds.isEmpty)

            Button("批量移除", role: .destructive) {
                showBatchRemoveConfirm = true
            }
            .controlSize(.small)
            .disabled(vm.selectedEntryIds.isEmpty)

            Button("完成") {
                vm.isSelectionMode = false
                vm.selectedEntryIds.removeAll()
            }
            .controlSize(.small)
        }
        .padding(.horizontal, AppDesign.shelfHorizontalPadding)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var toastOverlay: some View {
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
            .padding(.bottom, 22)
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
            .padding(.bottom, 22)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var contentArea: some View {
        let items = vm.shelfItems
        if vm.isLoading && vm.entries.isEmpty {
            ProgressView("正在加载书库...")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if items.isEmpty {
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
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if vm.viewMode == .grid {
            ScrollView {
                VStack(spacing: 0) {
                    if vm.isSelectionMode {
                        selectionContextBar
                            .padding(.top, topBarInset)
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
                                    onOpen: { Task { await vm.openBook(entry) } },
                                    onEnhance: { vm.onEnhanceBook?(entry) },
                                    onToggleSelect: { vm.toggleSelection(entry.id) },
                                    onRevealInFinder: { vm.revealInFinder(path: entry.path) },
                                    onCreateCollection: {
                                        vm.collectionNameDialog = .create(entryIds: [entry.id])
                                    },
                                    onAddToCollection: { colId in
                                        Task { await vm.addEntries([entry.id], toCollection: colId) }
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
                                    onDissolve: { Task { await vm.dissolveCollection(id: col.id) } }
                                )
                            }
                        }
                    }
                    .padding(.horizontal, AppDesign.shelfHorizontalPadding)
                    .padding(.top, vm.isSelectionMode ? 6 : topBarInset + 6)
                    .padding(.bottom, 20)
                }
            }
        } else {
            VStack(spacing: 0) {
                if vm.isSelectionMode {
                    selectionContextBar
                        .padding(.top, topBarInset)
                } else {
                    Color.clear
                        .frame(height: topBarInset)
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
                    onToggleSelect: { id in vm.toggleSelection(id) },
                    onOpenCollection: { col in vm.openedCollectionId = col.id },
                    onRevealInFinder: { path in vm.revealInFinder(path: path) },
                    onCreateCollection: { ids in vm.collectionNameDialog = .create(entryIds: ids) },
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
