import CoreGraphics
import Foundation

public enum LibrarySort: String, CaseIterable, Identifiable, Codable, Sendable {
    case recent
    case added
    case title
    case progress

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .recent: return "最近阅读"
        case .added: return "最近添加"
        case .title: return "书名"
        case .progress: return "阅读进度"
        }
    }
}

public enum LibraryFilter: String, CaseIterable, Identifiable, Codable, Sendable {
    case all
    case starred
    case reading
    case unread
    case finished
    case missing

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .all: return "全部"
        case .starred: return "收藏"
        case .reading: return "在读"
        case .unread: return "未读"
        case .finished: return "已读"
        case .missing: return "失效"
        }
    }
}

public enum LibraryViewMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case grid
    case list

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .grid: return "网格"
        case .list: return "列表"
        }
    }
}

public enum LibraryPrefsStore {
    private static let sortKey = "comic.library.sort"
    private static let filterKey = "comic.library.filter"
    private static let viewKey = "comic.library.view"
    private static let watchFoldersKey = "comic.library.watchFolders"
    private static let gridCardWidthKey = "comic.library.gridCardWidth"

    public static let minGridCardWidth: CGFloat = 120
    public static let maxGridCardWidth: CGFloat = 240
    public static let defaultGridCardWidth: CGFloat = 168

    public static func clampGridCardWidth(_ width: CGFloat) -> CGFloat {
        guard width.isFinite else { return defaultGridCardWidth }
        return min(maxGridCardWidth, max(minGridCardWidth, width))
    }

    public static func loadSort() -> LibrarySort {
        guard let raw = UserDefaults.standard.string(forKey: sortKey),
              let val = LibrarySort(rawValue: raw) else { return .recent }
        return val
    }

    public static func saveSort(_ value: LibrarySort) {
        UserDefaults.standard.set(value.rawValue, forKey: sortKey)
    }

    public static func loadFilter() -> LibraryFilter {
        guard let raw = UserDefaults.standard.string(forKey: filterKey),
              let val = LibraryFilter(rawValue: raw) else { return .all }
        return val
    }

    public static func saveFilter(_ value: LibraryFilter) {
        UserDefaults.standard.set(value.rawValue, forKey: filterKey)
    }

    public static func loadViewMode() -> LibraryViewMode {
        guard let raw = UserDefaults.standard.string(forKey: viewKey),
              let val = LibraryViewMode(rawValue: raw) else { return .grid }
        return val
    }

    public static func saveViewMode(_ value: LibraryViewMode) {
        UserDefaults.standard.set(value.rawValue, forKey: viewKey)
    }

    public static func loadWatchFolders() -> [String] {
        UserDefaults.standard.stringArray(forKey: watchFoldersKey) ?? []
    }

    public static func saveWatchFolders(_ folders: [String]) {
        UserDefaults.standard.set(folders, forKey: watchFoldersKey)
    }

    public static func loadGridCardWidth(defaults: UserDefaults = .standard) -> CGFloat {
        guard defaults.object(forKey: gridCardWidthKey) != nil else {
            return defaultGridCardWidth
        }
        return clampGridCardWidth(CGFloat(defaults.double(forKey: gridCardWidthKey)))
    }

    public static func saveGridCardWidth(_ width: CGFloat, defaults: UserDefaults = .standard) {
        defaults.set(Double(clampGridCardWidth(width)), forKey: gridCardWidthKey)
    }
}
