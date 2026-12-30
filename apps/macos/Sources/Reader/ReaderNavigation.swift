import Foundation

public enum SpreadMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case single
    case double

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .single: return "单页"
        case .double: return "双页"
        }
    }
}

public enum ReadDirection: String, CaseIterable, Identifiable, Codable, Sendable {
    case ltr
    case rtl

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .ltr: return "从左到右"
        case .rtl: return "从右到左"
        }
    }
}

public enum FitMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case screen
    case smart

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .screen: return "适应窗口"
        case .smart: return "智能贴合"
        }
    }
}

public enum ReaderViewMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case page
    case webtoon

    public var id: String { rawValue }
}

public enum ReadingModeChoice: String, CaseIterable, Identifiable, Sendable {
    case single
    case double
    case webtoon

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .single: return "单页"
        case .double: return "双页"
        case .webtoon: return "竖读"
        }
    }
}

public enum ReaderNavigation {
    /// Map normalized progress ratio (0...1) to a 0-based page index.
    public static func progressIndex(ratio: Double, total: Int) -> Int {
        guard total > 0 else { return 0 }
        let clamped = min(1.0, max(0.0, ratio))
        return min(total - 1, Int(floor(clamped * Double(total))))
    }

    /// Align `index` to the leading page of its spread.
    /// When `coverOffset == true`, page 0 stands alone and pairs are (1,2), (3,4)...
    public static func alignIndex(
        _ index: Int,
        spread: SpreadMode,
        total: Int,
        coverOffset: Bool = false
    ) -> Int {
        guard total > 0 else { return 0 }
        var i = min(max(0, index), total - 1)
        if spread == .double {
            if coverOffset {
                if i > 0 && i % 2 == 0 {
                    i -= 1
                }
            } else {
                i -= i % 2
            }
        }
        return i
    }

    /// Visible page indexes for the current spread.
    public static func visiblePageIndexes(
        index: Int,
        spread: SpreadMode,
        total: Int,
        coverOffset: Bool = false
    ) -> [Int] {
        guard total > 0 else { return [] }
        let i = alignIndex(index, spread: spread, total: total, coverOffset: coverOffset)
        if spread == .double {
            if coverOffset && i == 0 {
                return [0]
            }
            if i + 1 < total {
                return [i, i + 1]
            }
        }
        return [i]
    }

    /// Step forward (`dir = 1`) or backward (`dir = -1`) by one spread or page.
    public static func stepIndex(
        index: Int,
        dir: Int,
        spread: SpreadMode,
        total: Int,
        coverOffset: Bool = false
    ) -> Int {
        guard total > 0 else { return 0 }
        let normalizedDir = dir >= 0 ? 1 : -1
        let cur = alignIndex(index, spread: spread, total: total, coverOffset: coverOffset)
        if spread == .double && coverOffset {
            if normalizedDir == 1 {
                if cur == 0 {
                    return min(total - 1, 1)
                }
                return alignIndex(cur + 2, spread: .double, total: total, coverOffset: true)
            } else {
                if cur <= 1 {
                    return 0
                }
                return alignIndex(cur - 2, spread: .double, total: total, coverOffset: true)
            }
        }
        let step = spread == .double ? 2 : 1
        return alignIndex(cur + normalizedDir * step, spread: spread, total: total, coverOffset: coverOffset)
    }

    /// Build double-page spreads for `total` pages.
    /// - Any page index in `widePages` stands alone (`[i]`).
    /// - When `coverOffset == true`, page 0 stands alone (even if not in `widePages`).
    /// - Non-wide portrait pages pair up naturally and re-pair cleanly right after any wide page.
    public static func buildSpreads(
        total: Int,
        coverOffset: Bool = false,
        widePages: Set<Int> = []
    ) -> [[Int]] {
        guard total > 0 else { return [] }
        var spreads: [[Int]] = []
        spreads.reserveCapacity((total + 1) / 2 + widePages.count)
        var i = 0
        while i < total {
            if widePages.contains(i) || (coverOffset && i == 0) {
                spreads.append([i])
                i += 1
            } else if i + 1 < total && !widePages.contains(i + 1) {
                spreads.append([i, i + 1])
                i += 2
            } else {
                spreads.append([i])
                i += 1
            }
        }
        return spreads
    }

    /// Align `index` to the leading page of its spread, keeping wide pages alone.
    public static func alignIndex(
        _ index: Int,
        spread: SpreadMode,
        total: Int,
        coverOffset: Bool = false,
        widePages: Set<Int>
    ) -> Int {
        guard total > 0 else { return 0 }
        let clamped = min(max(0, index), total - 1)
        if spread != .double || widePages.isEmpty {
            return alignIndex(clamped, spread: spread, total: total, coverOffset: coverOffset)
        }
        let spreads = buildSpreads(total: total, coverOffset: coverOffset, widePages: widePages)
        guard let found = spreads.first(where: { $0.contains(clamped) }), let first = found.first else {
            return clamped
        }
        return first
    }

    /// Visible page indexes for the current spread, keeping wide pages alone.
    public static func visiblePageIndexes(
        index: Int,
        spread: SpreadMode,
        total: Int,
        coverOffset: Bool = false,
        widePages: Set<Int>
    ) -> [Int] {
        guard total > 0 else { return [] }
        let clamped = min(max(0, index), total - 1)
        if spread != .double || widePages.isEmpty {
            return visiblePageIndexes(index: clamped, spread: spread, total: total, coverOffset: coverOffset)
        }
        let spreads = buildSpreads(total: total, coverOffset: coverOffset, widePages: widePages)
        return spreads.first(where: { $0.contains(clamped) }) ?? [clamped]
    }

    /// Step forward (`dir >= 0`) or backward (`dir < 0`) by one spread or page, keeping wide pages alone.
    public static func stepIndex(
        index: Int,
        dir: Int,
        spread: SpreadMode,
        total: Int,
        coverOffset: Bool = false,
        widePages: Set<Int>
    ) -> Int {
        guard total > 0 else { return 0 }
        let clamped = min(max(0, index), total - 1)
        if spread != .double || widePages.isEmpty {
            return stepIndex(index: clamped, dir: dir, spread: spread, total: total, coverOffset: coverOffset)
        }
        let normalizedDir = dir >= 0 ? 1 : -1
        let spreads = buildSpreads(total: total, coverOffset: coverOffset, widePages: widePages)
        guard let pos = spreads.firstIndex(where: { $0.contains(clamped) }) else {
            return clamped
        }
        let targetPos = min(max(0, pos + normalizedDir), spreads.count - 1)
        return spreads[targetPos][0]
    }

    /// Translate a 3-way mode selection (`single` / `double` / `webtoon`) into view, optional spread, and aligned page index.
    /// Entering `webtoon` preserves the user's previous `spread` choice (`spread: nil`).
    public static func readingModeTarget(
        choice: ReadingModeChoice,
        currentIndex: Int,
        total: Int,
        coverOffset: Bool = false,
        widePages: Set<Int> = []
    ) -> (view: ReaderViewMode, spread: SpreadMode?, index: Int) {
        switch choice {
        case .webtoon:
            return (.webtoon, nil, alignIndex(currentIndex, spread: .single, total: total))
        case .single:
            return (.page, .single, alignIndex(currentIndex, spread: .single, total: total, coverOffset: coverOffset))
        case .double:
            return (.page, .double, alignIndex(currentIndex, spread: .double, total: total, coverOffset: coverOffset, widePages: widePages))
        }
    }

    /// Parse a 1-based user-entered page string into a clamped 0-based page index.
    public static func parseJumpPage(_ input: String, totalPages: Int) -> Int? {
        guard totalPages > 0 else { return nil }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), value >= 1 else { return nil }
        return min(value, totalPages) - 1
    }
}
