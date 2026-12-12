import DaemonClient
import DesignSystem
import SwiftUI

struct LibraryTableView: View {
    let entries: [LibraryEntry]
    let collectionItems: [(collection: LibraryCollection, volumes: [LibraryEntry])]
    let collections: [LibraryCollection]
    let isSelectionMode: Bool
    let selectedEntryIds: Set<String>
    let onOpenBook: (LibraryEntry) -> Void
    let onEnhanceBook: (LibraryEntry) -> Void
    let onToggleSelect: (String) -> Void
    let onOpenCollection: (LibraryCollection) -> Void
    let onRevealInFinder: (String) -> Void
    let onCreateCollection: ([String]) -> Void
    let onAddToCollection: (String, String) -> Void
    let onRemoveEntry: (LibraryEntry) -> Void

    var body: some View {
        VStack(spacing: 0) {
            if !collectionItems.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(collectionItems, id: \.collection.id) { item in
                            Button {
                                onOpenCollection(item.collection)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "books.vertical.fill")
                                        .foregroundStyle(Color.accentColor)
                                    Text(item.collection.title)
                                        .font(.callout.weight(.medium))
                                    Text("\(item.volumes.count) 卷")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(.regularMaterial, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, AppDesign.shelfHorizontalPadding)
                    .padding(.vertical, 10)
                }
                Divider()
            }

            Table(entries) {
                TableColumn("书名") { entry in
                    HStack(spacing: 10) {
                        if isSelectionMode {
                            Button {
                                onToggleSelect(entry.id)
                            } label: {
                                Image(systemName: selectedEntryIds.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selectedEntryIds.contains(entry.id) ? Color.accentColor : .secondary)
                            }
                            .buttonStyle(.plain)
                        }

                        AsyncCoverImage(
                            path: entry.coverPath,
                            coverLen: entry.coverLen,
                            coverMtime: entry.coverMtime,
                            maxPixelSize: 120
                        )
                        .frame(width: 30, height: 40)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.title)
                                .font(.body.weight(.medium))
                                .lineLimit(1)
                            Text(entry.path)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if isSelectionMode {
                            onToggleSelect(entry.id)
                        } else {
                            onOpenBook(entry)
                        }
                    }
                    .contextMenu {
                        rowContextMenu(entry)
                    }
                }
                .width(min: 240, ideal: 360)

                TableColumn("格式") { entry in
                    Text(entry.kind.uppercased())
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                .width(64)

                TableColumn("页数") { entry in
                    Text("\(entry.pageCount)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .width(64)

                TableColumn("进度") { entry in
                    let pct = entry.pageCount > 0
                        ? min(1.0, Double(entry.lastReadPage + (entry.lastReadPage > 0 ? 1 : 0)) / Double(entry.pageCount))
                        : 0
                    HStack(spacing: 8) {
                        ProgressView(value: pct)
                            .progressViewStyle(.linear)
                            .frame(width: 68)
                        Text(entry.lastReadPage > 0 ? "\(entry.lastReadPage + 1)/\(entry.pageCount)" : "未读")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .width(min: 130, ideal: 150)

                TableColumn("状态") { entry in
                    if !entry.missing && entry.pageCount == 0 {
                        StatusPill(text: "已损坏", tint: .orange)
                    } else {
                        let st = ShelfModel.bookStatus(entry: entry, page: entry.lastReadPage)
                        StatusPill(text: st.label, tint: tintColor(st))
                    }
                }
                .width(84)
            }
        }
    }

    private func tintColor(_ status: BookStatus) -> Color {
        switch status {
        case .reading: return .accentColor
        case .finished: return .green
        case .missing: return .red
        case .unread: return .secondary
        }
    }

    @ViewBuilder
    private func rowContextMenu(_ entry: LibraryEntry) -> some View {
        Button("打开阅读") { onOpenBook(entry) }
        if !entry.missing && entry.pageCount > 0 {
            Button("整本增强…") { onEnhanceBook(entry) }
        }
        Button("在 Finder 中显示") { onRevealInFinder(entry.path) }
        Divider()
        Button("新建合集...") { onCreateCollection([entry.id]) }
        if !collections.isEmpty {
            Menu("添加到合集") {
                ForEach(collections) { col in
                    Button(col.title) { onAddToCollection(entry.id, col.id) }
                }
            }
        }
        Divider()
        Button("从书库移除", role: .destructive) { onRemoveEntry(entry) }
    }
}
