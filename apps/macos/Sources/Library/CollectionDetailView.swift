import DaemonClient
import DesignSystem
import SwiftUI
import UniformTypeIdentifiers

struct CollectionDetailView: View {
    let collection: LibraryCollection
    let volumes: [LibraryEntry]
    @Bindable var vm: LibraryViewModel
    @State private var showAddBooksSheet = false

    private var gridColumns: [GridItem] {
        [
            GridItem(
                .adaptive(minimum: vm.gridCardWidth, maximum: vm.gridCardWidth),
                spacing: AppDesign.cardSpacing,
                alignment: .top
            )
        ]
    }

    private var activeCoverId: String? {
        ShelfModel.coverVolume(collection: collection, volumes: volumes)?.id
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(collection.title)
                        .font(.title3.weight(.semibold))
                    Text("共 \(volumes.count) 卷")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Picker("视图", selection: $vm.viewMode) {
                    Image(systemName: "square.grid.2x2")
                        .tag(LibraryViewMode.grid)
                        .help("网格视图 (⌘1)")
                    Image(systemName: "list.bullet")
                        .tag(LibraryViewMode.list)
                        .help("列表视图 (⌘2)")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 72)

                if let target = ShelfModel.continueVolume(volumes: volumes) {
                    Button {
                        Task { await vm.openBook(target) }
                    } label: {
                        Label("继续阅读", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                }

                Button("添加漫画…") {
                    showAddBooksSheet = true
                }

                if volumes.count >= 2 {
                    Button("按卷号排序") {
                        Task { await vm.sortCollectionNaturally(id: collection.id) }
                    }
                }

                Button("重命名") {
                    vm.collectionNameDialog = .rename(collectionId: collection.id, currentTitle: collection.title)
                }

                Button("解散合集", role: .destructive) {
                    vm.pendingDissolveCollection = collection
                }
            }
            .padding(.horizontal, AppDesign.shelfHorizontalPadding)
            .padding(.vertical, 12)

            Divider()

            if volumes.isEmpty {
                ContentUnavailableView(
                    "合集里还没有漫画",
                    systemImage: "books.vertical",
                    description: Text("点击上方「添加漫画…」收入卷目")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if vm.viewMode == .grid {
                gridContent
            } else {
                listContent
            }
        }
        .sheet(isPresented: $showAddBooksSheet) {
            AddBooksToCollectionSheet(
                collectionTitle: collection.title,
                candidates: vm.ungroupedEntries,
                onConfirm: { ids in
                    showAddBooksSheet = false
                    Task { await vm.addEntries(ids, toCollection: collection.id) }
                },
                onCancel: {
                    showAddBooksSheet = false
                }
            )
        }
    }

    private var gridContent: some View {
        ScrollView {
            LazyVGrid(columns: gridColumns, spacing: AppDesign.cardSpacing) {
                ForEach(Array(volumes.enumerated()), id: \.element.id) { idx, entry in
                    CollectionVolumeCardView(
                        index: idx,
                        totalCount: volumes.count,
                        entry: entry,
                        isCover: activeCoverId == entry.id,
                        onOpen: { Task { await vm.openBook(entry) } },
                        onEnhance: { vm.onEnhanceBook?(entry) },
                        onRevealInFinder: { vm.revealInFinder(path: entry.path) },
                        onSetCover: {
                            Task { await vm.setCollectionCover(id: collection.id, entryId: entry.id) }
                        },
                        onMove: { delta in
                            Task { await vm.moveEntry(entry.id, inCollection: collection.id, delta: delta) }
                        },
                        onRemoveFromCollection: {
                            Task { await vm.removeEntry(entry.id, fromCollection: collection.id) }
                        },
                        onDropReorder: { sourceId in
                            let reordered = CollectionSmartHelper.reorderedIds(
                                collection.entryIds,
                                moving: sourceId,
                                to: entry.id
                            )
                            guard reordered != collection.entryIds else { return }
                            Task { await vm.setCollectionOrder(id: collection.id, entryIds: reordered) }
                        }
                    )
                }
            }
            .padding(.horizontal, AppDesign.shelfHorizontalPadding)
            .padding(.vertical, 16)
        }
    }

    private var listContent: some View {
        List {
            ForEach(volumes, id: \.id) { entry in
                let idx = volumes.firstIndex(where: { $0.id == entry.id }) ?? 0
                let isCover = (activeCoverId == entry.id)
                HStack(spacing: 12) {
                    Image(systemName: "line.3.horizontal")
                        .font(.caption)
                        .foregroundStyle(.tertiary)

                    Text("\(idx + 1)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 24)

                    AsyncCoverImage(
                        path: entry.coverPath,
                        coverLen: entry.coverLen,
                        coverMtime: entry.coverMtime,
                        maxPixelSize: 160
                    )
                    .frame(width: 42, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(entry.title)
                                .font(.headline)
                                .lineLimit(1)
                            if isCover {
                                StatusPill(text: "封面", tint: .accentColor)
                            }
                        }
                        Text("\(entry.kind.uppercased()) · \(entry.pageCount) 页")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button {
                        Task { await vm.setCollectionCover(id: collection.id, entryId: entry.id) }
                    } label: {
                        Image(systemName: isCover ? "star.fill" : "star")
                            .font(.system(size: 12, weight: .medium))
                            .frame(width: 26, height: 26)
                            .contentShape(Rectangle())
                            .hoverHighlight(cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(isCover ? Color.accentColor : Color.secondary)
                    .help(isCover ? "当前合集封面" : "设为合集封面")

                    Button {
                        Task { await vm.moveEntry(entry.id, inCollection: collection.id, delta: -1) }
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 12, weight: .medium))
                            .frame(width: 26, height: 26)
                            .contentShape(Rectangle())
                            .hoverHighlight(cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(idx == 0 ? Color.secondary.opacity(0.4) : Color.primary)
                    .disabled(idx == 0)
                    .help("上移")

                    Button {
                        Task { await vm.moveEntry(entry.id, inCollection: collection.id, delta: 1) }
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 12, weight: .medium))
                            .frame(width: 26, height: 26)
                            .contentShape(Rectangle())
                            .hoverHighlight(cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(idx == volumes.count - 1 ? Color.secondary.opacity(0.4) : Color.primary)
                    .disabled(idx == volumes.count - 1)
                    .help("下移")

                    Button {
                        Task { await vm.removeEntry(entry.id, fromCollection: collection.id) }
                    } label: {
                        Image(systemName: "minus.circle")
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: 26, height: 26)
                            .contentShape(Rectangle())
                            .hoverHighlight(cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                    .help("移出合集")
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .onTapGesture {
                    Task { await vm.openBook(entry) }
                }
            }
            .onMove { source, destination in
                Task {
                    await vm.reorderEntries(inCollection: collection.id, fromOffsets: source, toOffset: destination)
                }
            }
        }
    }
}

private struct CollectionVolumeCardView: View {
    let index: Int
    let totalCount: Int
    let entry: LibraryEntry
    let isCover: Bool
    let onOpen: () -> Void
    let onEnhance: () -> Void
    let onRevealInFinder: () -> Void
    let onSetCover: () -> Void
    let onMove: (Int32) -> Void
    let onRemoveFromCollection: () -> Void
    let onDropReorder: (String) -> Void

    @State private var isHovering = false
    @State private var isDropTargeted = false

    private var status: BookStatus {
        ShelfModel.bookStatus(entry: entry, page: entry.lastReadPage)
    }

    private var progress: Double {
        ShelfModel.entryProgressRatio(entry)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                AsyncCoverImage(
                    path: entry.coverPath,
                    coverLen: entry.coverLen,
                    coverMtime: entry.coverMtime,
                    maxPixelSize: 480,
                    placeholderTitle: entry.title
                )
                .aspectRatio(AppDesign.coverAspectRatio, contentMode: .fit)
                .overlay(alignment: .leading) {
                    LinearGradient(
                        colors: [Color.white.opacity(0.22), Color.clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 4)
                }
                .overlay(alignment: .bottom) {
                    if progress > 0 && !entry.missing {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Rectangle()
                                    .fill(Color.black.opacity(0.35))
                                Rectangle()
                                    .fill(Color.accentColor)
                                    .frame(width: geo.size.width * progress)
                            }
                        }
                        .frame(height: AppDesign.progressBarHeight)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: AppDesign.cardCornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: AppDesign.cardCornerRadius, style: .continuous)
                        .strokeBorder(
                            isDropTargeted ? Color.accentColor : Color.primary.opacity(0.09),
                            lineWidth: isDropTargeted ? 2.5 : 0.75
                        )
                )
                .overlay {
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: AppDesign.cardCornerRadius, style: .continuous)
                            .fill(Color.accentColor.opacity(0.18))
                            .overlay {
                                Text("松开调换顺序")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.accentColor, in: Capsule())
                                    .foregroundStyle(.white)
                            }
                    }
                }
                .shadow(
                    color: .black.opacity(isHovering ? 0.22 : 0.10),
                    radius: isHovering ? 12 : 5,
                    y: isHovering ? 6 : 2
                )

                VStack {
                    HStack(spacing: 4) {
                        Text("#\(index + 1)")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.58), in: Capsule())

                        if isCover {
                            Text("封面")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.92), in: Capsule())
                                .foregroundStyle(.white)
                        } else if !ShelfModel.canOpen(entry) {
                            if ShelfModel.isVolumeUnmounted(entry) {
                                Text("外置盘未连接")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color(nsColor: .systemGray).opacity(0.88), in: Capsule())
                                    .foregroundStyle(.white)
                            } else {
                                Text("缺失")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.red.opacity(0.9), in: Capsule())
                                    .foregroundStyle(.white)
                            }
                        } else if entry.enhanceState == "done" || entry.enhanceState == "completed" {
                            Text("已增强")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.green.opacity(0.88), in: Capsule())
                                .foregroundStyle(.white)
                        }

                        Spacer()

                        Menu {
                            volumeMenuItems
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 13, weight: .bold))
                                .coverOverlayCircle(size: 28)
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .frame(width: 28, height: 28)
                        .help("卷操作")
                        .opacity(isHovering ? 1 : 0)
                        .allowsHitTesting(isHovering)
                    }

                    Spacer()

                    if ShelfModel.canOpen(entry) && entry.pageCount > 0 {
                        HStack {
                            Spacer()
                            Button(action: onOpen) {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 13, weight: .semibold))
                                    .offset(x: 1)
                                    .coverOverlayCircle(size: 32, style: .accent)
                            }
                            .buttonStyle(.plain)
                            .help("打开阅读")
                            .opacity(isHovering ? 1 : 0)
                            .allowsHitTesting(isHovering)
                        }
                        .padding(.bottom, progress > 0 ? 4 : 0)
                    }
                }
                .padding(8)
            }
            .scaleEffect(isHovering ? 1.016 : 1.0)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(2)
                    .help(entry.title)

                HStack(spacing: 4) {
                    Text(entry.kind.uppercased())
                    Text("·")
                    Text("\(entry.pageCount) 页")
                    if status == .reading {
                        Text("· \(entry.lastReadPage + 1)/\(entry.pageCount)")
                            .foregroundStyle(Color.accentColor)
                    } else if status == .finished {
                        Text("· 已读完")
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.15)) {
                isHovering = hovering
            }
        }
        .onTapGesture(perform: onOpen)
        .onDrag {
            NSItemProvider(object: (CollectionSmartHelper.dragCollectionVolumePrefix + entry.id) as NSString)
        }
        .onDrop(of: [.plainText], isTargeted: $isDropTargeted) { providers in
            guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) }) else {
                return false
            }
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                let raw: String?
                if let str = item as? String {
                    raw = str
                } else if let data = item as? Data {
                    raw = String(data: data, encoding: .utf8)
                } else {
                    raw = nil
                }
                guard let raw, let sourceId = CollectionSmartHelper.decodeDraggedCollectionVolumeId(raw), sourceId != entry.id else {
                    return
                }
                Task { @MainActor in
                    onDropReorder(sourceId)
                }
            }
            return true
        }
        .contextMenu {
            volumeMenuItems
        }
    }

    @ViewBuilder
    private var volumeMenuItems: some View {
        Button("打开阅读", action: onOpen)
        if !entry.missing && entry.pageCount > 0 {
            Button("整本增强…", action: onEnhance)
        }
        Button("在 Finder 中显示", action: onRevealInFinder)
        Divider()
        Button(action: onSetCover) {
            if isCover {
                Label("设为合集封面", systemImage: "checkmark")
            } else {
                Text("设为合集封面")
            }
        }
        Button("前移一卷") { onMove(-1) }
            .disabled(index == 0)
        Button("后移一卷") { onMove(1) }
            .disabled(index >= totalCount - 1)
        Divider()
        Button("移出合集", role: .destructive, action: onRemoveFromCollection)
    }
}
