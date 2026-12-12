import DaemonClient
import DesignSystem
import SwiftUI

struct CollectionDetailView: View {
    let collection: LibraryCollection
    let volumes: [LibraryEntry]
    @Bindable var vm: LibraryViewModel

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

                if let target = ShelfModel.continueVolume(volumes: volumes) {
                    Button {
                        Task { await vm.openBook(target) }
                    } label: {
                        Label("继续阅读", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                }

                Button("重命名") {
                    vm.collectionNameDialog = .rename(collectionId: collection.id, currentTitle: collection.title)
                }

                Button("解散合集", role: .destructive) {
                    Task { await vm.dissolveCollection(id: collection.id) }
                }
            }
            .padding()

            Divider()

            List {
                ForEach(volumes, id: \.id) { entry in
                    let idx = volumes.firstIndex(where: { $0.id == entry.id }) ?? 0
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
                            Text(entry.title)
                                .font(.headline)
                            Text("\(entry.kind.uppercased()) · \(entry.pageCount) 页")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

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
}
