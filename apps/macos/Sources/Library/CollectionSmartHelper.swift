import DaemonClient
import Foundation

public struct SeriesSuggestion: Identifiable, Sendable, Equatable {
    public let id: String
    public let suggestedTitle: String
    public let entries: [LibraryEntry]

    public init(id: String, suggestedTitle: String, entries: [LibraryEntry]) {
        self.id = id
        self.suggestedTitle = suggestedTitle
        self.entries = entries
    }
}

public enum CollectionSmartHelper {
    public static let dragBookPrefix = "purecomic-book-id:"
    public static let dragCollectionVolumePrefix = "purecomic-col-vol:"

    public static func reorderedIds(_ ids: [String], moving sourceId: String, to targetId: String) -> [String] {
        guard sourceId != targetId,
              let fromIdx = ids.firstIndex(of: sourceId),
              let toIdx = ids.firstIndex(of: targetId) else {
            return ids
        }
        var copy = ids
        let item = copy.remove(at: fromIdx)
        copy.insert(item, at: toIdx)
        return copy
    }

    public static func decodeDraggedCollectionVolumeId(_ payload: String) -> String? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(dragCollectionVolumePrefix) else { return nil }
        let id = String(trimmed.dropFirst(dragCollectionVolumePrefix.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }

    private static let archiveExtensions: Set<String> = [
        "cbz", "cbr", "cb7", "zip", "rar", "7z", "pdf", "epub", "mobi", "azw", "azw3",
    ]

    private static let genericFolderNames: Set<String> = [
        "downloads", "desktop", "documents", "comics", "comic", "manga", "books",
        "下载", "桌面", "文稿", "文档", "漫画", "书籍", "图书", "library", "书库",
    ]

    private static let bracketPrefixRegex = try! NSRegularExpression(
        pattern: #"^\s*(?:[\[【][^\]】]{1,24}[\]】]\s*)+"#
    )

    private static let trailingPatterns: [NSRegularExpression] = [
        #"[\s._\-–—·]+(?:第\s*\d+(?:\.\d+)?\s*[卷话話册冊回部集章篇]?|卷\s*\d+(?:\.\d+)?|册\s*\d+(?:\.\d+)?|[vV](?:ol(?:ume)?)?\.?\s*\d+(?:\.\d+)?|[cC](?:h(?:apter)?)?\.?\s*\d+(?:\.\d+)?|#\s*\d+(?:\.\d+)?)\s*$"#,
        #"[\s._\-–—·]*(?:第\s*\d+(?:\.\d+)?\s*[卷话話册冊回部集章篇]|卷\s*\d+(?:\.\d+)?|[vV]ol(?:ume)?\.?\s*\d+(?:\.\d+)?|[cC]h(?:apter)?\.?\s*\d+(?:\.\d+)?|#\s*\d+(?:\.\d+)?)\s*$"#,
        #"[\s._\-–—·]*[\(（\[【]\s*(?:全一?[卷册冊话話]|上|中|下|完结|完|前篇|后篇|後篇|番外|外传|外傳|单行本|掃圖|扫图|汉化|漢化|修正|高清|[vV](?:ol)?\.?\s*\d+|\d+)\s*[\)）\]】]\s*$"#,
        #"[\s._\-–—·]+(?:上|中|下|完|完结)\s*$"#,
        #"[\s._\-–—]+\d{1,4}(?:\.\d+)?\s*$"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    public static func naturalSort(_ entries: [LibraryEntry]) -> [LibraryEntry] {
        entries.sorted { a, b in
            let byTitle = a.title.localizedStandardCompare(b.title)
            if byTitle != .orderedSame {
                return byTitle == .orderedAscending
            }
            let byPath = a.path.localizedStandardCompare(b.path)
            if byPath != .orderedSame {
                return byPath == .orderedAscending
            }
            return a.id < b.id
        }
    }

    public static func encodeDraggedBookIds(_ ids: [String]) -> String {
        dragBookPrefix + ids.joined(separator: ",")
    }

    public static func decodeDraggedBookIds(_ payload: String) -> [String]? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(dragBookPrefix) else { return nil }
        let body = trimmed.dropFirst(dragBookPrefix.count)
        let ids = body
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return ids.isEmpty ? nil : ids
    }

    public static func normalizeSeriesTitle(_ rawTitle: String) -> String {
        var text = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        let nsExt = (text as NSString).pathExtension.lowercased()
        if archiveExtensions.contains(nsExt) {
            text = (text as NSString).deletingPathExtension
        }

        // Strip leading [author]/[group] brackets only when meaningful title remains.
        let prefixRange = NSRange(text.startIndex..<text.endIndex, in: text)
        if let match = bracketPrefixRegex.firstMatch(in: text, range: prefixRange),
           let swiftRange = Range(match.range, in: text) {
            let candidate = String(text[swiftRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.count >= 2 {
                text = candidate
            }
        }

        // Repeatedly strip trailing volume/chapter/tag suffixes.
        for _ in 0..<5 {
            var changed = false
            for regex in trailingPatterns {
                let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
                if let match = regex.firstMatch(in: text, range: fullRange),
                   let swiftRange = Range(match.range, in: text) {
                    let candidate = String(text[..<swiftRange.lowerBound])
                        .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "_-–—·:：")))
                    if candidate.count >= 2 {
                        text = candidate
                        changed = true
                    }
                }
            }
            if !changed { break }
        }

        // Collapse duplicate internal whitespace.
        let collapsed = text
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "_-–—·:：")))
        return collapsed
    }

    public static func suggestCollectionTitle(for entries: [LibraryEntry]) -> String {
        guard !entries.isEmpty else { return "" }

        let normalized = entries.map { normalizeSeriesTitle($0.title) }.filter { !$0.isEmpty }
        if entries.count == 1, let first = normalized.first {
            return first
        }

        if !normalized.isEmpty {
            var counts: [String: (display: String, count: Int)] = [:]
            for title in normalized {
                let key = title.lowercased()
                if let existing = counts[key] {
                    counts[key] = (existing.display, existing.count + 1)
                } else {
                    counts[key] = (title, 1)
                }
            }
            if let best = counts.values.max(by: { $0.count < $1.count }),
               Double(best.count) / Double(entries.count) >= 0.6,
               best.display.count >= 2 {
                return best.display
            }
        }

        if let prefix = commonPrefixTitle(entries.map { normalizeSeriesTitle($0.title) }), prefix.count >= 2 {
            return prefix
        }

        let parentNames = Set(entries.map { entry -> String in
            URL(fileURLWithPath: entry.path).deletingLastPathComponent().lastPathComponent
        })
        if parentNames.count == 1, let parent = parentNames.first {
            let trimmedParent = parent.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedParent.count >= 2 && !genericFolderNames.contains(trimmedParent.lowercased()) {
                return trimmedParent
            }
        }

        if let first = normalized.first, !first.isEmpty {
            return first
        }
        return entries[0].title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func detectSeriesSuggestions(
        entries: [LibraryEntry],
        collections: [LibraryCollection]
    ) -> [SeriesSuggestion] {
        var groupedIds = Set<String>()
        for col in collections {
            for id in col.entryIds {
                groupedIds.insert(id)
            }
        }

        var buckets: [String: [LibraryEntry]] = [:]
        var displayTitles: [String: String] = [:]

        for entry in entries where !groupedIds.contains(entry.id) {
            let normalized = normalizeSeriesTitle(entry.title)
            guard normalized.count >= 2 else { continue }
            let key = normalized.lowercased()
            buckets[key, default: []].append(entry)
            if displayTitles[key] == nil {
                displayTitles[key] = normalized
            }
        }

        var suggestions: [SeriesSuggestion] = []
        for (key, group) in buckets where group.count >= 2 {
            let sorted = naturalSort(group)
            let title = displayTitles[key] ?? suggestCollectionTitle(for: sorted)
            suggestions.append(SeriesSuggestion(id: key, suggestedTitle: title, entries: sorted))
        }

        suggestions.sort { a, b in
            if a.entries.count != b.entries.count {
                return a.entries.count > b.entries.count
            }
            return a.suggestedTitle.localizedStandardCompare(b.suggestedTitle) == .orderedAscending
        }
        return suggestions
    }

    private static func commonPrefixTitle(_ titles: [String]) -> String? {
        let nonEmpty = titles.filter { !$0.isEmpty }
        guard var prefix = nonEmpty.first else { return nil }
        for title in nonEmpty.dropFirst() {
            var idx = prefix.startIndex
            var otherIdx = title.startIndex
            while idx < prefix.endIndex && otherIdx < title.endIndex {
                if prefix[idx].lowercased() == title[otherIdx].lowercased() {
                    idx = prefix.index(after: idx)
                    otherIdx = title.index(after: otherIdx)
                } else {
                    break
                }
            }
            prefix = String(prefix[..<idx])
            if prefix.isEmpty { return nil }
        }

        let cleaned = normalizeSeriesTitle(prefix)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "_-–—·:：([（【")))
        return cleaned.isEmpty ? nil : cleaned
    }
}
