import Foundation

public struct NoiseOption: Identifiable, Equatable, Sendable {
    public let level: Int8
    public let shortLabel: String
    public let fullLabel: String

    public var id: Int8 { level }

    public init(level: Int8, shortLabel: String, fullLabel: String) {
        self.level = level
        self.shortLabel = shortLabel
        self.fullLabel = fullLabel
    }
}

public struct EngineProfile: Identifiable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let sceneTag: String
    public let subtitle: String
    public let recommended: Bool
    public let available: Bool
    public let detail: String
    public let scales: [UInt8]
    public let noiseOptions: [NoiseOption]

    public var defaultScale: UInt8 { scales.first ?? 2 }
    public var scalesLabel: String { scales.map { "\($0)×" }.joined(separator: "/") }
    public var supportsNoise: Bool { !noiseOptions.isEmpty }

    public func clampedScale(_ current: UInt8) -> UInt8 {
        scales.contains(current) ? current : defaultScale
    }

    public func clampedNoise(_ current: Int8) -> Int8? {
        guard supportsNoise else { return nil }
        if noiseOptions.contains(where: { $0.level == current }) {
            return current
        }
        return noiseOptions.first?.level
    }
}

public enum EngineCatalog {
    public static let goldenOrder: [String] = [
        "apisr-coreml",
        "mangajanai-coreml",
        "span-coreml",
    ]

    public static func normalizeEngineId(_ raw: String?) -> String {
        guard let raw else { return "apisr-coreml" }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "auto", "apisr-coreml", "apisr",
             "realesrgan", "realesrgan-coreml", "esrgan-coreml", "esrgan-anime",
             "realcugan", "realcugan-coreml", "realcugan_coreml",
             "waifu2x", "waifu2x-coreml", "waifu2x_coreml", "coreml":
            return "apisr-coreml"
        case "mangajanai-coreml", "mangajanai", "manga-janai":
            return "mangajanai-coreml"
        case "span-coreml", "span", "modernspanimation", "hfa2kspan",
             "animevideo", "animevideo-coreml", "avd":
            return "span-coreml"
        default:
            return goldenOrder.contains(raw) ? raw : "apisr-coreml"
        }
    }

    public static func profiles(from rawEngines: [EngineInfo]) -> [EngineProfile] {
        guard !rawEngines.isEmpty else {
            return goldenOrder.map { buildProfile(id: $0, info: nil) }
        }
        let byId = Dictionary(uniqueKeysWithValues: rawEngines.map { ($0.id, $0) })
        let ordered = goldenOrder.compactMap { id -> EngineProfile? in
            guard let info = byId[id] else { return nil }
            return buildProfile(id: id, info: info)
        }
        let availableOnly = ordered.filter(\.available)
        if !availableOnly.isEmpty {
            return availableOnly
        }
        if !ordered.isEmpty {
            return ordered
        }
        return goldenOrder.map { id in
            buildProfile(id: id, info: nil)
        }
    }

    public static func profile(id: String, in rawEngines: [EngineInfo]) -> EngineProfile {
        let normalized = normalizeEngineId(id)
        let info = rawEngines.first(where: { $0.id == normalized })
        return buildProfile(id: normalized, info: info)
    }

    private static func buildProfile(id: String, info: EngineInfo?) -> EngineProfile {
        switch id {
        case "mangajanai-coreml":
            let scales = info?.scales.isEmpty == false ? info!.scales : [2]
            return EngineProfile(
                id: id,
                displayName: "MangaJaNai",
                sceneTag: "黑白漫专精",
                subtitle: "保留细腻网点 · 黑墨白纸 · 极速",
                recommended: false,
                available: info?.available ?? true,
                detail: info?.detail ?? "",
                scales: scales,
                noiseOptions: []
            )
        case "span-coreml":
            let scales = info?.scales.isEmpty == false ? info!.scales : [2]
            return EngineProfile(
                id: id,
                displayName: "SPAN 2×",
                sceneTag: "水彩 / 原味",
                subtitle: "保留水彩纸纹与笔触 · 极速不改原画风",
                recommended: false,
                available: info?.available ?? true,
                detail: info?.detail ?? "",
                scales: scales,
                noiseOptions: []
            )
        default:
            let scales = info?.scales.isEmpty == false ? info!.scales : [2, 4]
            return EngineProfile(
                id: "apisr-coreml",
                displayName: "APISR",
                sceneTag: "全能精修",
                subtitle: "彩漫与黑白漫均佳 · 线条锐利干净",
                recommended: true,
                available: info?.available ?? true,
                detail: info?.detail ?? "",
                scales: scales,
                noiseOptions: []
            )
        }
    }
}
