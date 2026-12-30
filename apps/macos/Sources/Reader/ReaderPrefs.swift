import AppKit
import DaemonClient
import Foundation
import SwiftUI

public enum ReaderKeyPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case standard
    case wasd
    case vim
    case oneHand

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .standard: return "标准"
        case .wasd: return "WASD"
        case .vim: return "Vim"
        case .oneHand: return "单手"
        }
    }

    public var summary: String {
        switch self {
        case .standard: return "← / → / Space"
        case .wasd: return "A / D · W / S"
        case .vim: return "H / L · K / J"
        case .oneHand: return "Z / X · Space"
        }
    }

    public var turnKeysHint: String {
        switch self {
        case .standard: return "← / → / Space / 滚轮"
        case .wasd: return "A / D / W / S / ← / → / Space"
        case .vim: return "H / L / K / J / ← / → / Space"
        case .oneHand: return "Z / X / ← / → / Space"
        }
    }

    public enum KeyAction: Equatable, Sendable {
        case visualLeft
        case visualRight
        case stepForward
        case stepBackward
    }

    public func action(for key: String) -> KeyAction? {
        switch key.lowercased() {
        case "a" where self == .wasd: return .visualLeft
        case "d" where self == .wasd: return .visualRight
        case "w" where self == .wasd: return .stepBackward
        case "s" where self == .wasd: return .stepForward
        case "h" where self == .vim: return .visualLeft
        case "l" where self == .vim: return .visualRight
        case "k" where self == .vim: return .stepBackward
        case "j" where self == .vim: return .stepForward
        case "z" where self == .oneHand: return .stepBackward
        case "x" where self == .oneHand: return .stepForward
        default: return nil
        }
    }
}

public enum ReaderDisplayStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case native
    case book
    case gallery

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .native: return "原版"
        case .book: return "实体书"
        case .gallery: return "画册"
        }
    }

    public var summary: String {
        switch self {
        case .native: return "无边铺满 · 零缝直拼，最大可视面积"
        case .book: return "呼吸留白 · 纸张投影与双页书脊折痕"
        case .gallery: return "展陈留白 · 外角微圆角与无折痕悬浮投影"
        }
    }
}

public enum ReaderBgId: String, CaseIterable, Identifiable, Codable, Sendable {
    case black
    case dark
    case softGray
    case white
    case sepia

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .black: return "纯黑"
        case .dark: return "深灰"
        case .softGray: return "柔灰"
        case .white: return "纯白"
        case .sepia: return "护眼纸"
        }
    }

    /// True when canvas is dark and overlay controls should use light foreground.
    public var onDark: Bool {
        switch self {
        case .black, .dark: return true
        case .softGray, .white, .sepia: return false
        }
    }

    public var nsColor: NSColor {
        switch self {
        case .black: return NSColor(srgbRed: 0x0C / 255.0, green: 0x0C / 255.0, blue: 0x0E / 255.0, alpha: 1)
        case .dark: return NSColor(srgbRed: 0x1C / 255.0, green: 0x1C / 255.0, blue: 0x1E / 255.0, alpha: 1)
        case .softGray: return NSColor(srgbRed: 0xEF / 255.0, green: 0xEF / 255.0, blue: 0xF3 / 255.0, alpha: 1)
        case .white: return NSColor.white
        case .sepia: return NSColor(srgbRed: 0xF2 / 255.0, green: 0xEA / 255.0, blue: 0xD9 / 255.0, alpha: 1)
        }
    }

    public var swiftUIColor: Color {
        Color(nsColor: nsColor)
    }

    public var hudForeground: Color {
        onDark ? .white : Color(nsColor: NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1))
    }

    public var hudBackground: Color {
        onDark
            ? Color.black.opacity(0.68)
            : Color.white.opacity(0.84)
    }
}

public struct BookReaderPref: Codable, Sendable, Equatable {
    public var pageIndex: Int
    public var spread: SpreadMode
    public var direction: ReadDirection
    public var fit: FitMode
    public var view: ReaderViewMode?
    public var coverOffset: Bool
    public var aiEngineId: String?
    public var aiScale: Int?
    public var aiNoise: Int?
    public var bookmarks: [Int]
    public var autoCropMargins: Bool?
    public var autoDetectWideSpread: Bool?

    public init(
        pageIndex: Int = 0,
        spread: SpreadMode = .single,
        direction: ReadDirection = .ltr,
        fit: FitMode = .screen,
        view: ReaderViewMode? = nil,
        coverOffset: Bool = false,
        aiEngineId: String? = nil,
        aiScale: Int? = nil,
        aiNoise: Int? = nil,
        bookmarks: [Int] = [],
        autoCropMargins: Bool? = nil,
        autoDetectWideSpread: Bool? = nil
    ) {
        self.pageIndex = pageIndex
        self.spread = spread
        self.direction = direction
        self.fit = fit
        self.view = view
        self.coverOffset = coverOffset
        self.aiEngineId = aiEngineId
        self.aiScale = aiScale
        self.aiNoise = aiNoise
        self.bookmarks = bookmarks
        self.autoCropMargins = autoCropMargins
        self.autoDetectWideSpread = autoDetectWideSpread
    }

    private enum CodingKeys: String, CodingKey {
        case pageIndex
        case spread
        case direction
        case fit
        case view
        case coverOffset
        case aiEngineId
        case aiScale
        case aiNoise
        case bookmarks
        case autoCropMargins
        case autoDetectWideSpread
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.pageIndex = try c.decodeIfPresent(Int.self, forKey: .pageIndex) ?? 0
        self.spread = try c.decodeIfPresent(SpreadMode.self, forKey: .spread) ?? .single
        self.direction = try c.decodeIfPresent(ReadDirection.self, forKey: .direction) ?? .ltr
        self.fit = try c.decodeIfPresent(FitMode.self, forKey: .fit) ?? .screen
        self.view = try c.decodeIfPresent(ReaderViewMode.self, forKey: .view)
        self.coverOffset = try c.decodeIfPresent(Bool.self, forKey: .coverOffset) ?? false
        self.aiEngineId = try c.decodeIfPresent(String.self, forKey: .aiEngineId)
        self.aiScale = try c.decodeIfPresent(Int.self, forKey: .aiScale)
        self.aiNoise = try c.decodeIfPresent(Int.self, forKey: .aiNoise)
        self.bookmarks = try c.decodeIfPresent([Int].self, forKey: .bookmarks) ?? []
        self.autoCropMargins = try c.decodeIfPresent(Bool.self, forKey: .autoCropMargins)
        self.autoDetectWideSpread = try c.decodeIfPresent(Bool.self, forKey: .autoDetectWideSpread)
    }
}

public enum ReaderPrefsStore {
    private static let booksKey = "comic.reader.prefs"
    private static let bgKey = "comic.reader.bg"
    private static let displayStyleKey = "comic.reader.displayStyle"
    private static let engineKey = "comic.reader.engine"
    private static let aiOnKey = "comic.reader.aiOn"
    private static let scaleKey = "comic.enhanceScale"
    private static let noiseKey = "comic.enhanceNoise"
    private static let webtoonWidthKey = "comic.reader.webtoonWidth"
    private static let autoCropKey = "comic.reader.autoCropMargins"
    private static let autoDetectWideKey = "comic.reader.autoDetectWideSpread"
    private static let colorFilterKey = "comic.reader.colorFilter"
    private static let hybridBwRoutingKey = "comic.reader.hybridBwRouting"
    private static let keyPresetKey = "comic.reader.keyPreset"

    private static func normalizedKey(_ source: String) -> String {
        source.replacingOccurrences(of: "\\", with: "/")
    }

    private static func loadAllBooks() -> [String: BookReaderPref] {
        guard let data = UserDefaults.standard.data(forKey: booksKey),
              let decoded = try? JSONDecoder().decode([String: BookReaderPref].self, from: data) else {
            return [:]
        }
        return decoded
    }

    public static func loadBookPref(source: String) -> BookReaderPref {
        let all = loadAllBooks()
        return all[normalizedKey(source)] ?? BookReaderPref()
    }

    public static func saveBookPref(_ pref: BookReaderPref, source: String) {
        var all = loadAllBooks()
        all[normalizedKey(source)] = pref
        if let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: booksKey)
        }
    }

    @MainActor
    public static func loadBg() -> ReaderBgId {
        if let raw = UserDefaults.standard.string(forKey: bgKey),
           let bg = ReaderBgId(rawValue: raw) {
            return bg
        }
        let isDark = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark ? .dark : .white
    }

    public static func saveBg(_ bg: ReaderBgId) {
        UserDefaults.standard.set(bg.rawValue, forKey: bgKey)
    }

    public static func loadDisplayStyle() -> ReaderDisplayStyle {
        guard let raw = UserDefaults.standard.string(forKey: displayStyleKey),
              let style = ReaderDisplayStyle(rawValue: raw) else {
            return .native
        }
        return style
    }

    public static func saveDisplayStyle(_ style: ReaderDisplayStyle) {
        UserDefaults.standard.set(style.rawValue, forKey: displayStyleKey)
    }

    public static func loadEngineId() -> String {
        EngineCatalog.normalizeEngineId(UserDefaults.standard.string(forKey: engineKey))
    }

    public static func saveEngineId(_ id: String) {
        UserDefaults.standard.set(id, forKey: engineKey)
    }

    public static func loadAiEnhanceOn() -> Bool {
        UserDefaults.standard.bool(forKey: aiOnKey)
    }

    public static func saveAiEnhanceOn(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: aiOnKey)
    }

    public static func loadEnhanceScale() -> Int {
        let s = UserDefaults.standard.integer(forKey: scaleKey)
        return (s == 2 || s == 4) ? s : 2
    }

    public static func saveEnhanceScale(_ scale: Int) {
        UserDefaults.standard.set(scale == 4 ? 4 : 2, forKey: scaleKey)
    }

    public static func loadEnhanceNoise() -> Int {
        let n = UserDefaults.standard.integer(forKey: noiseKey)
        return (0...3).contains(n) ? n : 0
    }

    public static func saveEnhanceNoise(_ noise: Int) {
        UserDefaults.standard.set(min(3, max(0, noise)), forKey: noiseKey)
    }

    public static func loadWebtoonMaxWidth() -> CGFloat {
        let val = UserDefaults.standard.double(forKey: webtoonWidthKey)
        return val >= 480 ? CGFloat(val) : 860
    }

    public static func saveWebtoonMaxWidth(_ width: CGFloat) {
        UserDefaults.standard.set(Double(min(1400, max(480, width))), forKey: webtoonWidthKey)
    }

    public static func loadAutoCropMargins() -> Bool {
        UserDefaults.standard.bool(forKey: autoCropKey)
    }

    public static func saveAutoCropMargins(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: autoCropKey)
    }

    public static func loadAutoDetectWideSpread() -> Bool {
        guard UserDefaults.standard.object(forKey: autoDetectWideKey) != nil else {
            return true
        }
        return UserDefaults.standard.bool(forKey: autoDetectWideKey)
    }

    public static func saveAutoDetectWideSpread(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: autoDetectWideKey)
    }

    public static func loadColorFilter() -> ReaderColorFilter {
        guard let data = UserDefaults.standard.data(forKey: colorFilterKey),
              let decoded = try? JSONDecoder().decode(ReaderColorFilter.self, from: data) else {
            return .identity
        }
        return decoded
    }

    public static func saveColorFilter(_ filter: ReaderColorFilter) {
        if let data = try? JSONEncoder().encode(filter) {
            UserDefaults.standard.set(data, forKey: colorFilterKey)
        }
    }

    public static func loadHybridBwRouting() -> Bool {
        UserDefaults.standard.bool(forKey: hybridBwRoutingKey)
    }

    public static func saveHybridBwRouting(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: hybridBwRoutingKey)
    }

    public static func loadKeyPreset() -> ReaderKeyPreset {
        guard let raw = UserDefaults.standard.string(forKey: keyPresetKey),
              let preset = ReaderKeyPreset(rawValue: raw) else {
            return .standard
        }
        return preset
    }

    public static func saveKeyPreset(_ preset: ReaderKeyPreset) {
        UserDefaults.standard.set(preset.rawValue, forKey: keyPresetKey)
    }

    /// Import legacy Tauri `comic.reader.prefs` JSON (either a direct map or a wrapper object).
    @discardableResult
    public static func importLegacyPrefsJSON(_ data: Data) throws -> Int {
        let decoder = JSONDecoder()
        let importedMap: [String: BookReaderPref]
        if let direct = try? decoder.decode([String: BookReaderPref].self, from: data) {
            importedMap = direct
        } else if let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let inner = obj["comic.reader.prefs"] {
            if let innerStr = inner as? String, let innerData = innerStr.data(using: .utf8) {
                importedMap = try decoder.decode([String: BookReaderPref].self, from: innerData)
            } else {
                let innerData = try JSONSerialization.data(withJSONObject: inner)
                importedMap = try decoder.decode([String: BookReaderPref].self, from: innerData)
            }
        } else {
            throw NSError(
                domain: "ReaderPrefsStore",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "未识别的阅读偏好 JSON 格式"]
            )
        }

        var all = loadAllBooks()
        for (rawKey, pref) in importedMap {
            all[normalizedKey(rawKey)] = pref
        }
        if let encoded = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(encoded, forKey: booksKey)
        }
        return importedMap.count
    }
}
