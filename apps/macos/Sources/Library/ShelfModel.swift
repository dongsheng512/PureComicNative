import DaemonClient
import Foundation

public enum BookStatus: String, Sendable, Equatable {
    case missing
    case reading
    case unread
    case finished

    public var label: String {
        switch self {
        case .missing: return "文件缺失"
        case .reading: return "在读"
        case .unread: return "未读"
        case .finished: return "已读完"
        }
    }
}

public enum ShelfItem: Identifiable, Sendable, Equatable {
    case book(LibraryEntry)
    case collection(LibraryCollection, volumes: [LibraryEntry])

    public var id: String {
        switch self {
        case .book(let entry):
            return "book:\(entry.id)"
        case .collection(let col, _):
            return "col:\(col.id)"
        }
    }
}

public enum ShelfModel {
    private static func isFinished(_ entry: LibraryEntry, page: UInt32) -> Bool {
        page > 0 && entry.pageCount > 0 && page >= entry.pageCount - 1
    }

    public static func canOpen(_ entry: LibraryEntry) -> Bool {
        if !entry.missing { return true }
        if let out = entry.outputPath, !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return false
    }

    public static func isEnhancedFallbackOnly(_ entry: LibraryEntry) -> Bool {
        entry.missing && canOpen(entry)
    }

    public static func continueVolume(volumes: [LibraryEntry]) -> LibraryEntry? {
        let present = volumes.filter(canOpen)
        if present.isEmpty { return volumes.first }
        return present.max { stamp($0) < stamp($1) }
    }

    public static func bookStatus(entry: LibraryEntry, page: UInt32) -> BookStatus {
        if !canOpen(entry) { return .missing }
        if isFinished(entry, page: page) { return .finished }
        if page > 0 { return .reading }
        return .unread
    }

    public static func collectionStatus(
        volumes: [LibraryEntry],
        progressOf: (LibraryEntry) -> UInt32
    ) -> BookStatus {
        let readable = volumes.filter(canOpen)
        if readable.isEmpty {
            return .missing
        }
        let live = readable.map { bookStatus(entry: $0, page: progressOf($0)) }
        if live.contains(.reading) { return .reading }
        if live.contains(.finished) && live.contains(.unread) { return .reading }
        if live.allSatisfy({ $0 == .finished }) { return .finished }
        return .unread
    }

    public static func keep(status: BookStatus, filter: LibraryFilter) -> Bool {
        switch filter {
        case .all: return true
        case .missing: return status == .missing
        case .reading: return status == .reading
        case .unread: return status == .unread
        case .finished: return status == .finished
        }
    }

    public static func coverVolume(
        collection: LibraryCollection,
        volumes: [LibraryEntry]
    ) -> LibraryEntry? {
        if let coverId = collection.coverEntryId,
           let matched = volumes.first(where: { $0.id == coverId }) {
            return matched
        }
        return volumes.first
    }

    public static func buildShelf(
        entries: [LibraryEntry],
        collections: [LibraryCollection],
        query: String,
        filter: LibraryFilter,
        sort: LibrarySort,
        progressOf: (LibraryEntry) -> UInt32 = { $0.lastReadPage }
    ) -> [ShelfItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let byId = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        var grouped = Set<String>()
        var items: [ShelfItem] = []

        for collection in collections {
            let volumes = collection.entryIds.compactMap { byId[$0] }
            for v in volumes { grouped.insert(v.id) }
            guard collectionMatches(collection: collection, volumes: volumes, query: q) else { continue }
            guard keep(status: collectionStatus(volumes: volumes, progressOf: progressOf), filter: filter) else { continue }
            items.append(.collection(collection, volumes: volumes))
        }

        for entry in entries where !grouped.contains(entry.id) {
            if !q.isEmpty,
               !entry.title.lowercased().contains(q),
               !entry.path.lowercased().contains(q) {
                continue
            }
            guard keep(status: bookStatus(entry: entry, page: progressOf(entry)), filter: filter) else { continue }
            items.append(.book(entry))
        }

        items.sort { compareShelf($0, $1, sort: sort, progressOf: progressOf) }
        return items
    }

    private static func collectionMatches(
        collection: LibraryCollection,
        volumes: [LibraryEntry],
        query: String
    ) -> Bool {
        if query.isEmpty { return true }
        if collection.title.lowercased().contains(query) { return true }
        return volumes.contains {
            $0.title.lowercased().contains(query) || $0.path.lowercased().contains(query)
        }
    }

    private static func compareShelf(
        _ a: ShelfItem,
        _ b: ShelfItem,
        sort: LibrarySort,
        progressOf: (LibraryEntry) -> UInt32
    ) -> Bool {
        switch sort {
        case .title:
            return titleOf(a).localizedStandardCompare(titleOf(b)) == .orderedAscending
        case .added:
            return addedOf(a) > addedOf(b)
        case .progress:
            return progressRatio(a, progressOf: progressOf) > progressRatio(b, progressOf: progressOf)
        case .recent:
            return recentOf(a) > recentOf(b)
        }
    }

    private static func titleOf(_ item: ShelfItem) -> String {
        switch item {
        case .book(let e): return e.title
        case .collection(let c, _): return c.title
        }
    }

    private static func addedOf(_ item: ShelfItem) -> String {
        let list: [LibraryEntry] = switch item {
        case .book(let e): [e]
        case .collection(_, let vols): vols
        }
        return list.map(\.addedAt).max() ?? ""
    }

    private static func recentOf(_ item: ShelfItem) -> String {
        let list: [LibraryEntry] = switch item {
        case .book(let e): [e]
        case .collection(_, let vols): vols
        }
        return list.map(stamp).max() ?? ""
    }

    private static func stamp(_ entry: LibraryEntry) -> String {
        entry.lastOpenedAt ?? entry.addedAt
    }

    private static func progressRatio(
        _ item: ShelfItem,
        progressOf: (LibraryEntry) -> UInt32
    ) -> Double {
        let list: [LibraryEntry] = switch item {
        case .book(let e): [e]
        case .collection(_, let vols): vols
        }
        let live = list.filter { !$0.missing }
        guard !live.isEmpty else { return 0 }
        let sum = live.reduce(0.0) { acc, e in
            guard e.pageCount > 0 else { return acc }
            return acc + Double(progressOf(e)) / Double(e.pageCount)
        }
        return sum / Double(live.count)
    }

    public static func computeCollectionReorder(
        ids: [String],
        fromOffsets: IndexSet,
        toOffset: Int
    ) -> (updated: [String], steps: [(entryId: String, delta: Int32)]) {
        guard let source = fromOffsets.first, ids.indices.contains(source) else {
            return (ids, [])
        }
        let rawTarget = toOffset > source ? toOffset - 1 : toOffset
        let target = min(max(0, rawTarget), ids.count - 1)
        guard target != source else {
            return (ids, [])
        }
        var updated = ids
        let movedId = updated.remove(at: source)
        updated.insert(movedId, at: target)
        let delta: Int32 = target > source ? 1 : -1
        let steps = Array(repeating: (entryId: movedId, delta: delta), count: abs(target - source))
        return (updated, steps)
    }
}
