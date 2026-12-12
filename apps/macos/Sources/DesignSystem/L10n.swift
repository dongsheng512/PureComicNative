import Foundation

public enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case zhHans = "zh-Hans"
    case en

    private static let key = "comic.app.language"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .system: return L10n.tr("settings.language.system", language: .system, fallback: "跟随系统")
        case .zhHans: return "简体中文"
        case .en: return "English"
        }
    }

    public static func load() -> AppLanguage {
        guard let raw = UserDefaults.standard.string(forKey: key),
              let lang = AppLanguage(rawValue: raw) else {
            return .system
        }
        return lang
    }

    public func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.key)
    }
}

public enum L10n {
    public static func tr(
        _ key: String,
        language: AppLanguage = AppLanguage.load(),
        fallback: String? = nil
    ) -> String {
        let code: String
        switch language {
        case .system:
            let preferred = Locale.preferredLanguages.first ?? "zh-Hans"
            code = preferred.hasPrefix("en") ? "en" : "zh-Hans"
        case .zhHans:
            code = "zh-Hans"
        case .en:
            code = "en"
        }

        if let url = Bundle.module.url(
            forResource: "Localizable",
            withExtension: "strings",
            subdirectory: nil,
            localization: code
        ),
           let table = NSDictionary(contentsOf: url) as? [String: String],
           let value = table[key] {
            return value
        }

        if let path = Bundle.module.path(forResource: code, ofType: "lproj"),
           let langBundle = Bundle(path: path) {
            let value = langBundle.localizedString(forKey: key, value: "__MISSING__", table: nil)
            if value != "__MISSING__" {
                return value
            }
        }

        let value = Bundle.module.localizedString(forKey: key, value: "__MISSING__", table: nil)
        if value != "__MISSING__" {
            return value
        }
        return fallback ?? key
    }
}
