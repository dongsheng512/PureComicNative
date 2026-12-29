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
        "realcugan-coreml",
        "span-coreml",
        "apisr-coreml",
        "mangajanai-coreml",
        "animevideo-coreml",
        "realesrgan-coreml",
    ]

    public static func normalizeEngineId(_ raw: String?) -> String {
        guard let raw else { return "realcugan-coreml" }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "auto", "realcugan", "realcugan-coreml", "realcugan_coreml",
             "waifu2x", "waifu2x-coreml", "waifu2x_coreml", "coreml":
            return "realcugan-coreml"
        case "span-coreml", "span", "hfa2kspan":
            return "span-coreml"
        case "apisr-coreml", "apisr":
            return "apisr-coreml"
        case "mangajanai-coreml", "mangajanai", "manga-janai":
            return "mangajanai-coreml"
        case "animevideo", "animevideo-coreml", "avd":
            return "animevideo-coreml"
        case "realesrgan", "realesrgan-coreml", "esrgan-coreml", "esrgan-anime":
            return "realesrgan-coreml"
        default:
            return goldenOrder.contains(raw) ? raw : "realcugan-coreml"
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
        case "span-coreml":
            let scales = info?.scales.isEmpty == false ? info!.scales : [2]
            return EngineProfile(
                id: id,
                displayName: "SPAN 2×",
                subtitle: "2× 极速保真 · 0.8MB ANE 亚秒出图",
                recommended: false,
                available: info?.available ?? true,
                detail: info?.detail ?? "",
                scales: scales,
                noiseOptions: []
            )
        case "apisr-coreml":
            let scales = info?.scales.isEmpty == false ? info!.scales : [2, 4]
            return EngineProfile(
                id: id,
                displayName: "APISR",
                subtitle: "2×/4× 彩漫精修 · 线条锐利无油画感",
                recommended: false,
                available: info?.available ?? true,
                detail: info?.detail ?? "",
                scales: scales,
                noiseOptions: []
            )
        case "mangajanai-coreml":
            let scales = info?.scales.isEmpty == false ? info!.scales : [2]
            return EngineProfile(
                id: id,
                displayName: "MangaJaNai",
                subtitle: "2× 黑白网点专精 · 彩页自动护色",
                recommended: false,
                available: info?.available ?? true,
                detail: info?.detail ?? "",
                scales: scales,
                noiseOptions: []
            )
        case "animevideo-coreml":
            let scales = info?.scales.isEmpty == false ? info!.scales : [4]
            return EngineProfile(
                id: id,
                displayName: "AnimeVideo v3",
                subtitle: "4× 极速超清 · 轻量高速模型",
                recommended: false,
                available: info?.available ?? true,
                detail: info?.detail ?? "",
                scales: scales,
                noiseOptions: []
            )
        case "realesrgan-coreml":
            let scales = info?.scales.isEmpty == false ? info!.scales : [4]
            return EngineProfile(
                id: id,
                displayName: "Real-ESRGAN 6B",
                subtitle: "4× 极致重绘 · 老旧模糊扫图精修",
                recommended: false,
                available: info?.available ?? true,
                detail: info?.detail ?? "",
                scales: scales,
                noiseOptions: []
            )
        default:
            let scales = info?.scales.isEmpty == false ? info!.scales : [2]
            let noiseOptions = parseNoiseOptions(from: info?.models ?? [])
            return EngineProfile(
                id: "realcugan-coreml",
                displayName: "Real-CUGAN",
                subtitle: "2× 护网点主力 · 线条锐利自然",
                recommended: true,
                available: info?.available ?? true,
                detail: info?.detail ?? "",
                scales: scales,
                noiseOptions: noiseOptions
            )
        }
    }

    private static func parseNoiseOptions(from models: [EngineModelInfo]) -> [NoiseOption] {
        let defaultOptions = [
            NoiseOption(level: 0, shortLabel: "保守", fullLabel: "保守（护网点）"),
            NoiseOption(level: 1, shortLabel: "轻度", fullLabel: "轻度去噪"),
            NoiseOption(level: 2, shortLabel: "标准", fullLabel: "标准去噪"),
            NoiseOption(level: 3, shortLabel: "强力", fullLabel: "强力去噪"),
        ]
        guard !models.isEmpty else { return defaultOptions }
        let parsed = models.compactMap { m -> NoiseOption? in
            let digits = m.id.trimmingCharacters(in: CharacterSet.decimalDigits.inverted)
            guard let level = Int8(digits) else { return nil }
            let short: String
            switch level {
            case 0: short = "保守"
            case 1: short = "轻度"
            case 2: short = "标准"
            default: short = "强力"
            }
            return NoiseOption(level: level, shortLabel: short, fullLabel: m.label)
        }
        return parsed.isEmpty ? defaultOptions : parsed
    }
}
