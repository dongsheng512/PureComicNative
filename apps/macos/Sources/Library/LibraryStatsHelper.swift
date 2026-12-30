import DaemonClient
import Foundation

public struct TagCount: Identifiable, Sendable, Equatable {
    public var id: String { tag }
    public let tag: String
    public let count: Int

    public init(tag: String, count: Int) {
        self.tag = tag
        self.count = count
    }
}

public struct LibraryReadingStats: Sendable, Equatable {
    public let totalBooks: Int
    public let collectionCount: Int
    public let finishedCount: Int
    public let readingCount: Int
    public let unreadCount: Int
    public let starredCount: Int
    public let totalReadSeconds: UInt64
    public let allTags: [TagCount]

    public init(
        totalBooks: Int,
        collectionCount: Int,
        finishedCount: Int,
        readingCount: Int,
        unreadCount: Int,
        starredCount: Int,
        totalReadSeconds: UInt64,
        allTags: [TagCount]
    ) {
        self.totalBooks = totalBooks
        self.collectionCount = collectionCount
        self.finishedCount = finishedCount
        self.readingCount = readingCount
        self.unreadCount = unreadCount
        self.starredCount = starredCount
        self.totalReadSeconds = totalReadSeconds
        self.allTags = allTags
    }
}

public enum LibraryStatsHelper {
    public static func formatReadDuration(_ seconds: UInt64) -> String {
        if seconds < 60 {
            return "不足 1 分钟"
        }
        let totalMinutes = seconds / 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours == 0 {
            return "\(minutes) 分钟"
        }
        if minutes == 0 {
            return "\(hours) 小时"
        }
        return "\(hours) 小时 \(minutes) 分"
    }

    public static func computeBasicStats(
        entries: [LibraryEntry],
        collections: [LibraryCollection],
        starredOf: (LibraryEntry) -> Bool = { _ in false },
        tagsOf: (LibraryEntry) -> [String] = { _ in [] },
        readSecondsOf: (LibraryEntry) -> UInt64 = { _ in 0 }
    ) -> LibraryReadingStats {
        var finishedCount = 0
        var readingCount = 0
        var unreadCount = 0
        var starredCount = 0
        var totalReadSeconds: UInt64 = 0
        var tagCounts: [String: Int] = [:]

        for entry in entries {
            switch ShelfModel.bookStatus(entry: entry, page: entry.lastReadPage) {
            case .finished:
                finishedCount += 1
            case .reading:
                readingCount += 1
            case .unread:
                unreadCount += 1
            case .missing:
                break
            }

            if starredOf(entry) {
                starredCount += 1
            }

            totalReadSeconds += readSecondsOf(entry)

            var seen = Set<String>()
            for rawTag in tagsOf(entry) {
                let tag = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !tag.isEmpty, seen.insert(tag).inserted else { continue }
                tagCounts[tag, default: 0] += 1
            }
        }

        let allTags = tagCounts
            .map { TagCount(tag: $0.key, count: $0.value) }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count {
                    return lhs.count > rhs.count
                }
                return lhs.tag.localizedStandardCompare(rhs.tag) == .orderedAscending
            }

        return LibraryReadingStats(
            totalBooks: entries.count,
            collectionCount: collections.count,
            finishedCount: finishedCount,
            readingCount: readingCount,
            unreadCount: unreadCount,
            starredCount: starredCount,
            totalReadSeconds: totalReadSeconds,
            allTags: allTags
        )
    }
}
