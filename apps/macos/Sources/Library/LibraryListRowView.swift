import DaemonClient
import DesignSystem
import SwiftUI

struct LibraryListRowView: View {
    let entry: LibraryEntry
    let collections: [LibraryCollection]
    let isSelectionMode: Bool
    let isSelected: Bool
    let onOpen: () -> Void
    let onEnhance: (() -> Void)?
    let onToggleSelect: () -> Void
    let onRevealInFinder: () -> Void
    let onCreateCollection: () -> Void
    let onAddToCollection: (String) -> Void
    let onRemove: () -> Void

    init(
        entry: LibraryEntry,
        collections: [LibraryCollection],
        isSelectionMode: Bool,
        isSelected: Bool,
        onOpen: @escaping () -> Void,
        onEnhance: (() -> Void)? = nil,
        onToggleSelect: @escaping () -> Void,
        onRevealInFinder: @escaping () -> Void,
        onCreateCollection: @escaping () -> Void,
        onAddToCollection: @escaping (String) -> Void,
        onRemove: @escaping () -> Void
    ) {
        self.entry = entry
        self.collections = collections
        self.isSelectionMode = isSelectionMode
        self.isSelected = isSelected
        self.onOpen = onOpen
        self.onEnhance = onEnhance
        self.onToggleSelect = onToggleSelect
        self.onRevealInFinder = onRevealInFinder
        self.onCreateCollection = onCreateCollection
        self.onAddToCollection = onAddToCollection
        self.onRemove = onRemove
    }

    var body: some View {
        HStack(spacing: 12) {
            if isSelectionMode {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .font(.title3)
            }

            AsyncCoverImage(
                path: entry.coverPath,
                coverLen: entry.coverLen,
                coverMtime: entry.coverMtime,
                maxPixelSize: 160,
                placeholderTitle: ""
            )
            .frame(width: 44, height: 58)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text(entry.title)
                    .font(.headline)
                    .lineLimit(1)
                Text(entry.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            HStack(spacing: 8) {
                if !ShelfModel.canOpen(entry) {
                    Text("缺失")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.red)
                } else if ShelfModel.isEnhancedFallbackOnly(entry) {
                    Text("仅增强版")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.blue)
                } else if entry.lastReadPage > 0 {
                    Text("第 \(entry.lastReadPage + 1)/\(entry.pageCount) 页")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                } else {
                    Text("\(entry.pageCount) 页")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Text(entry.kind.uppercased())
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.14), in: Capsule())
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            if isSelectionMode {
                onToggleSelect()
            } else {
                onOpen()
            }
        }
        .contextMenu {
            Button("打开阅读", action: onOpen)
            if let onEnhance, !entry.missing {
                Button("整本增强…", action: onEnhance)
            }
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
}
