import AppKit
import SwiftUI

public enum AppAppearance: String, CaseIterable, Identifiable, Codable, Sendable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    public var symbolName: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

    public var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    public var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    public func toggled(effectiveScheme: ColorScheme) -> AppAppearance {
        effectiveScheme == .dark ? .light : .dark
    }

    @MainActor
    public func applyToApp() {
        NSApp?.appearance = nsAppearance
    }

    private static let storageKey = "comic.app.appearance"

    public static func load() -> AppAppearance {
        guard let raw = UserDefaults.standard.string(forKey: storageKey),
              let value = AppAppearance(rawValue: raw) else {
            return .system
        }
        return value
    }

    public func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.storageKey)
    }
}

public enum AppDesign {
    public static let cardCornerRadius: CGFloat = 8
    public static let cardSpacing: CGFloat = 20
    public static let shelfHorizontalPadding: CGFloat = 24
    public static let progressBarHeight: CGFloat = 3
    public static let coverAspectRatio: CGFloat = 5.0 / 7.0
    public static let gridCardWidth: CGFloat = 168
    public static let gridMinCardWidth: CGFloat = gridCardWidth
    public static let gridMaxCardWidth: CGFloat = gridCardWidth
}

public struct StatusPill: View {
    public let text: String
    public let tint: Color

    public init(text: String, tint: Color) {
        self.text = text
        self.tint = tint
    }

    public var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.16), in: Capsule())
            .foregroundStyle(tint)
    }
}

public struct CapacitySegment: Identifiable, Sendable {
    public let id: String
    public let label: String
    public let bytes: UInt64
    public let color: Color

    public init(id: String, label: String, bytes: UInt64, color: Color) {
        self.id = id
        self.label = label
        self.bytes = bytes
        self.color = color
    }
}

public struct CapacityBarView: View {
    public let segments: [CapacitySegment]
    public let totalBytes: UInt64

    public init(segments: [CapacitySegment], totalBytes: UInt64) {
        self.segments = segments
        self.totalBytes = totalBytes
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let denom = max(1, totalBytes)
                let active = segments.filter { $0.bytes > 0 }

                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.secondary.opacity(0.16))

                    if !active.isEmpty {
                        HStack(spacing: 1) {
                            ForEach(active) { seg in
                                let ratio = CGFloat(seg.bytes) / CGFloat(denom)
                                Rectangle()
                                    .fill(seg.color)
                                    .frame(width: max(4, width * ratio))
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
            }
            .frame(height: 12)

            HStack(spacing: 14) {
                ForEach(segments) { seg in
                    HStack(spacing: 5) {
                        Circle()
                            .fill(seg.color)
                            .frame(width: 8, height: 8)
                        Text(seg.label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
