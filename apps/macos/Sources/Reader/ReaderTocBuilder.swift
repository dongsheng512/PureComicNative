import DaemonClient
import Foundation
import PDFKit

public struct ReaderTocItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let pageIndex: Int
    public let level: Int

    public init(id: String, title: String, pageIndex: Int, level: Int = 0) {
        self.id = id
        self.title = title
        self.pageIndex = pageIndex
        self.level = level
    }
}

public enum ReaderTocBuilder {
    /// Build a table of contents for a comic/PDF from PDF outline or multi-folder page names.
    public static func build(sourcePath: String, pages: [ReaderPageMeta]) -> [ReaderTocItem] {
        if sourcePath.lowercased().hasSuffix(".pdf") {
            let outline = pdfOutline(url: URL(fileURLWithPath: sourcePath))
            if !outline.isEmpty {
                return outline
            }
        }
        return folderChapters(from: pages)
    }

    /// Recursively extract PDF outline entries mapped to 0-based page indexes.
    public static func pdfOutline(url: URL) -> [ReaderTocItem] {
        guard let document = PDFDocument(url: url),
              let root = document.outlineRoot else {
            return []
        }
        let pageCount = document.pageCount
        guard pageCount > 0 else { return [] }

        var items: [ReaderTocItem] = []

        func traverse(_ node: PDFOutline, level: Int) {
            for i in 0..<node.numberOfChildren {
                guard let child = node.child(at: i) else { continue }
                let label = child.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let destPage = child.destination?.page ?? (child.action as? PDFActionGoTo)?.destination.page
                if !label.isEmpty, let destPage {
                    let pageIndex = document.index(for: destPage)
                    if pageIndex != NSNotFound && pageIndex >= 0 && pageIndex < pageCount {
                        items.append(
                            ReaderTocItem(
                                id: "pdf-\(items.count)-\(pageIndex)",
                                title: label,
                                pageIndex: pageIndex,
                                level: level
                            )
                        )
                    }
                }
                traverse(child, level: level + 1)
            }
        }

        traverse(root, level: 0)
        return items
    }

    /// Group pages by directory segments from `ReaderPageMeta.name`.
    /// Only emits items when at least 2 distinct chapters exist.
    public static func folderChapters(from pages: [ReaderPageMeta]) -> [ReaderTocItem] {
        let sorted = pages.sorted { $0.index < $1.index }
        let entries: [(index: Int, dirParts: [String])] = sorted.compactMap { meta in
            let normalized = meta.name.replacingOccurrences(of: "\\", with: "/")
            let parts = normalized.split(separator: "/").map(String.init).filter { !$0.isEmpty }
            guard parts.count >= 2 else { return nil }
            return (Int(meta.index), Array(parts.dropLast()))
        }
        guard !entries.isEmpty else { return [] }

        // Strip any single leading folder shared by every page that has directory segments
        // (e.g. `MyBook/Chapter 01/001.jpg`, `MyBook/Chapter 02/001.jpg` -> `Chapter 01`, `Chapter 02`).
        var commonPrefixCount = 0
        if entries.count == sorted.count, let firstParts = entries.first?.dirParts {
            let minLen = entries.map(\.dirParts.count).min() ?? 0
            while commonPrefixCount < minLen - 1 {
                let candidate = firstParts[commonPrefixCount]
                if entries.allSatisfy({ $0.dirParts[commonPrefixCount] == candidate }) {
                    commonPrefixCount += 1
                } else {
                    break
                }
            }
        }

        var items: [ReaderTocItem] = []
        var seenChapters: Set<String> = []
        var previousChapter: String?

        for entry in entries {
            let trimmed = Array(entry.dirParts.dropFirst(commonPrefixCount))
            guard !trimmed.isEmpty else { continue }
            let chapterKey = trimmed.joined(separator: " / ")
            if chapterKey != previousChapter {
                previousChapter = chapterKey
                seenChapters.insert(chapterKey)
                items.append(
                    ReaderTocItem(
                        id: "dir-\(items.count)-\(entry.index)",
                        title: chapterKey,
                        pageIndex: entry.index,
                        level: max(0, trimmed.count - 1)
                    )
                )
            }
        }

        guard seenChapters.count >= 2 else { return [] }
        return items
    }

    /// Return the identifier of the active chapter for `currentPage`.
    public static func activeItemId(in items: [ReaderTocItem], currentPage: Int) -> String? {
        guard !items.isEmpty else { return nil }
        var active: ReaderTocItem?
        for item in items where item.pageIndex <= currentPage {
            active = item
        }
        return active?.id ?? items.first?.id
    }
}
