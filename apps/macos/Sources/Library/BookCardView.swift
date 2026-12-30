import AppKit
import DaemonClient
import DesignSystem
import SwiftUI
import UniformTypeIdentifiers

struct BookCardView: View {
    let entry: LibraryEntry
    let collections: [LibraryCollection]
    let isSelectionMode: Bool
    let isSelected: Bool
    let draggedSelectionIds: [String]
    let onOpen: () -> Void
    let onEnhance: (() -> Void)?
    let onToggleStar: () -> Void
    let onEditTags: () -> Void
    let onSelectWithModifiers: (_ command: Bool, _ shift: Bool) -> Void
    let onRevealInFinder: () -> Void
    let onCreateCollection: () -> Void
    let onAddToCollection: (String) -> Void
    let onDropToCreateCollection: ([String]) -> Void
    let onRemove: () -> Void

    @State private var isHovering = false
    @State private var isBookDropTargeted = false

    init(
        entry: LibraryEntry,
        collections: [LibraryCollection],
        isSelectionMode: Bool,
        isSelected: Bool,
        draggedSelectionIds: [String] = [],
        onOpen: @escaping () -> Void,
        onEnhance: (() -> Void)? = nil,
        onToggleStar: @escaping () -> Void = {},
        onEditTags: @escaping () -> Void = {},
        onSelectWithModifiers: @escaping (_ command: Bool, _ shift: Bool) -> Void,
        onRevealInFinder: @escaping () -> Void,
        onCreateCollection: @escaping () -> Void,
        onAddToCollection: @escaping (String) -> Void,
        onDropToCreateCollection: @escaping ([String]) -> Void = { _ in },
        onRemove: @escaping () -> Void
    ) {
        self.entry = entry
        self.collections = collections
        self.isSelectionMode = isSelectionMode
        self.isSelected = isSelected
        self.draggedSelectionIds = draggedSelectionIds
        self.onOpen = onOpen
        self.onEnhance = onEnhance
        self.onToggleStar = onToggleStar
        self.onEditTags = onEditTags
        self.onSelectWithModifiers = onSelectWithModifiers
        self.onRevealInFinder = onRevealInFinder
        self.onCreateCollection = onCreateCollection
        self.onAddToCollection = onAddToCollection
        self.onDropToCreateCollection = onDropToCreateCollection
        self.onRemove = onRemove
    }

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
                // Subtle left-edge book spine highlight
                .overlay(alignment: .leading) {
                    LinearGradient(
                        colors: [Color.white.opacity(0.22), Color.clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 4)
                }
                // Sleek 3pt bottom-edge progress rail flush inside cover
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
                            (isSelected || isBookDropTargeted) ? Color.accentColor : Color.primary.opacity(0.09),
                            lineWidth: (isSelected || isBookDropTargeted) ? 2.5 : 0.75
                        )
                )
                .overlay {
                    if isBookDropTargeted {
                        RoundedRectangle(cornerRadius: AppDesign.cardCornerRadius, style: .continuous)
                            .fill(Color.accentColor.opacity(0.18))
                            .overlay {
                                Text("松开新建合集")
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

                // Top-right badge / hover menu
                VStack {
                    HStack {
                        if !ShelfModel.canOpen(entry) {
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
                        } else if ShelfModel.isEnhancedFallbackOnly(entry) {
                            Text("仅增强版")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.blue.opacity(0.9), in: Capsule())
                                .foregroundStyle(.white)
                        } else if entry.pageCount == 0 {
                            Text("已损坏")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.orange.opacity(0.92), in: Capsule())
                                .foregroundStyle(.white)
                        } else if entry.enhanceState == "done" || entry.enhanceState == "completed" {
                            Text("已增强")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.green.opacity(0.88), in: Capsule())
                                .foregroundStyle(.white)
                        }
                        Spacer()
                        if isSelectionMode {
                            if isSelected {
                                ZStack {
                                    Circle()
                                        .fill(.white)
                                        .frame(width: 20, height: 20)
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 22))
                                        .foregroundStyle(Color.accentColor)
                                }
                                .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                            } else {
                                Circle()
                                    .fill(Color.black.opacity(0.38))
                                    .frame(width: 22, height: 22)
                                    .overlay(
                                        Circle()
                                            .strokeBorder(.white, lineWidth: 1.75)
                                    )
                                    .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                            }
                        } else {
                            Menu {
                                menuItems
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 13, weight: .bold))
                                    .coverOverlayCircle(size: 28)
                            }
                            .menuStyle(.button)
                            .buttonStyle(.plain)
                            .menuIndicator(.hidden)
                            .frame(width: 28, height: 28)
                            .help("更多操作")
                            .opacity(isHovering ? 1 : 0)
                            .allowsHitTesting(isHovering)
                        }
                    }
                    Spacer()
                    if !isSelectionMode {
                        HStack {
                            Button(action: onToggleStar) {
                                Image(systemName: entry.starred ? "star.fill" : "star")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(
                                        entry.starred
                                            ? AnyShapeStyle(Color(nsColor: NSColor(srgbRed: 0.96, green: 0.64, blue: 0.06, alpha: 1)))
                                            : AnyShapeStyle(.primary)
                                    )
                                    .coverOverlayCircle(size: 28, style: .frosted)
                            }
                            .buttonStyle(.plain)
                            .help(entry.starred ? "取消收藏" : "收藏")
                            .opacity((entry.starred || isHovering) ? 1 : 0)
                            .allowsHitTesting(entry.starred || isHovering)

                            Spacer()

                            if ShelfModel.canOpen(entry) && entry.pageCount > 0 {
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
                        }
                        .padding(.bottom, progress > 0 ? 4 : 0)
                    }
                }
                .padding(8)
            }
            .scaleEffect(isHovering && !isSelectionMode ? 1.016 : 1.0)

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

                if !entry.tags.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(Array(entry.tags.prefix(2)), id: \.self) { tag in
                            Text(tag)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                        }
                        if entry.tags.count > 2 {
                            Text("+\(entry.tags.count - 2)")
                                .font(.system(size: 10, weight: .medium).monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.15)) {
                isHovering = hovering
            }
        }
        .onTapGesture {
            let flags = NSEvent.modifierFlags
            let command = flags.contains(.command)
            let shift = flags.contains(.shift)
            if isSelectionMode || command || shift {
                onSelectWithModifiers(command, shift)
            } else {
                onOpen()
            }
        }
        .onDrag {
            let ids: [String] = (isSelectionMode && isSelected && !draggedSelectionIds.isEmpty)
                ? draggedSelectionIds
                : [entry.id]
            let payload = CollectionSmartHelper.encodeDraggedBookIds(ids)
            return NSItemProvider(object: payload as NSString)
        }
        .onDrop(of: [.plainText], isTargeted: $isBookDropTargeted) { providers in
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
                guard let raw, let draggedIds = CollectionSmartHelper.decodeDraggedBookIds(raw) else { return }
                let combined = Array(Set(draggedIds + [entry.id]))
                guard combined.count >= 2 else { return }
                Task { @MainActor in
                    onDropToCreateCollection(combined)
                }
            }
            return true
        }
        .contextMenu {
            menuItems
        }
    }

    @ViewBuilder
    private var menuItems: some View {
        Button("打开阅读", action: onOpen)
        if let onEnhance, !entry.missing && entry.pageCount > 0 {
            Button("整本增强…", action: onEnhance)
        }
        Button(entry.starred ? "取消收藏" : "收藏", action: onToggleStar)
        Button("编辑标签…", action: onEditTags)
        Button("在 Finder 中显示", action: onRevealInFinder)
        Divider()
        Button("新建合集...", action: onCreateCollection)
        if !collections.isEmpty {
            Menu("添加到合集") {
                ForEach(collections) { col in
                    Button(col.title) {
                        onAddToCollection(col.id)
                    }
                }
            }
        }
        Divider()
        Button("从书库移除", role: .destructive, action: onRemove)
    }
}
