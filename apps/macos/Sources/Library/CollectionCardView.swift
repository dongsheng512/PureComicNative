import DaemonClient
import DesignSystem
import SwiftUI
import UniformTypeIdentifiers

struct CollectionCardView: View {
    let collection: LibraryCollection
    let volumes: [LibraryEntry]
    let onOpenCollection: () -> Void
    let onContinueReading: () -> Void
    let onRename: () -> Void
    let onDissolve: () -> Void
    let onDropBooks: ([String]) -> Void

    @State private var isHovering = false
    @State private var isDropTargeted = false

    init(
        collection: LibraryCollection,
        volumes: [LibraryEntry],
        onOpenCollection: @escaping () -> Void,
        onContinueReading: @escaping () -> Void,
        onRename: @escaping () -> Void,
        onDissolve: @escaping () -> Void,
        onDropBooks: @escaping ([String]) -> Void = { _ in }
    ) {
        self.collection = collection
        self.volumes = volumes
        self.onOpenCollection = onOpenCollection
        self.onContinueReading = onContinueReading
        self.onRename = onRename
        self.onDissolve = onDissolve
        self.onDropBooks = onDropBooks
    }

    private var coverEntry: LibraryEntry? {
        ShelfModel.coverVolume(collection: collection, volumes: volumes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    RoundedRectangle(cornerRadius: AppDesign.cardCornerRadius, style: .continuous)
                        .fill(Color.secondary.opacity(0.10))
                        .offset(x: 6, y: -6)

                    RoundedRectangle(cornerRadius: AppDesign.cardCornerRadius, style: .continuous)
                        .fill(Color.secondary.opacity(0.16))
                        .offset(x: 3, y: -3)

                    AsyncCoverImage(
                        path: coverEntry?.coverPath,
                        coverLen: coverEntry?.coverLen,
                        coverMtime: coverEntry?.coverMtime,
                        maxPixelSize: 480,
                        placeholderTitle: collection.title
                    )
                    .clipShape(RoundedRectangle(cornerRadius: AppDesign.cardCornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: AppDesign.cardCornerRadius, style: .continuous)
                            .strokeBorder(
                                isDropTargeted ? Color.accentColor : Color.primary.opacity(0.1),
                                lineWidth: isDropTargeted ? 2.5 : 0.75
                            )
                    )
                    .overlay {
                        if isDropTargeted {
                            RoundedRectangle(cornerRadius: AppDesign.cardCornerRadius, style: .continuous)
                                .fill(Color.accentColor.opacity(0.18))
                                .overlay {
                                    Text("松开加入合集")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color.accentColor, in: Capsule())
                                        .foregroundStyle(.white)
                                }
                        }
                    }
                    .shadow(
                        color: .black.opacity(isHovering ? 0.22 : 0.12),
                        radius: isHovering ? 12 : 6,
                        y: isHovering ? 6 : 3
                    )
                }
                .aspectRatio(AppDesign.coverAspectRatio, contentMode: .fit)

                VStack {
                    HStack {
                        HStack(spacing: 4) {
                            Image(systemName: "books.vertical.fill")
                            Text("\(volumes.count) 卷")
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.58), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
                        )

                        Spacer()

                        Menu {
                            collectionMenuItems
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 13, weight: .bold))
                                .coverOverlayCircle(size: 28)
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .frame(width: 28, height: 28)
                        .help("合集操作")
                        .opacity(isHovering ? 1 : 0)
                        .allowsHitTesting(isHovering)
                    }

                    Spacer()

                    HStack {
                        Spacer()
                        Button(action: onContinueReading) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .offset(x: 1)
                                .coverOverlayCircle(size: 32, style: .accent)
                        }
                        .buttonStyle(.plain)
                        .help("继续阅读")
                        .opacity(isHovering ? 1 : 0)
                        .allowsHitTesting(isHovering)
                    }
                }
                .padding(8)
            }
            .scaleEffect(isHovering ? 1.016 : 1.0)

            VStack(alignment: .leading, spacing: 2) {
                Text(collection.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(2)

                Text("\(volumes.count) 卷 · 合集")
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
        .onTapGesture(perform: onOpenCollection)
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
                guard let raw, let ids = CollectionSmartHelper.decodeDraggedBookIds(raw) else { return }
                Task { @MainActor in
                    onDropBooks(ids)
                }
            }
            return true
        }
        .contextMenu {
            collectionMenuItems
        }
    }

    @ViewBuilder
    private var collectionMenuItems: some View {
        Button("继续阅读", action: onContinueReading)
        Button("查看卷目", action: onOpenCollection)
        Divider()
        Button("重命名合集...", action: onRename)
        Button("解散合集", role: .destructive, action: onDissolve)
    }
}
