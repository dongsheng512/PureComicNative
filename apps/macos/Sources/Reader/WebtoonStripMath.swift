import Foundation

public enum WebtoonStripMath {
    public static let defaultAspect: CGFloat = 1735.0 / 1200.0
    public static let stripBehind = 1
    public static let stripAhead = 2

    /// Median of positive finite samples; nil until at least 3 exist.
    public static func medianSample(_ values: [CGFloat]) -> CGFloat? {
        let known = values.filter { $0.isFinite && $0 > 0 }.sorted()
        guard known.count >= 3 else { return nil }
        let mid = known.count / 2
        if known.count % 2 == 0 {
            return (known[mid - 1] + known[mid]) / 2.0
        }
        return known[mid]
    }

    /// Column width in points for the vertical strip.
    /// Caps at viewport width, user max width, and 1:1 physical pixel sharpness (`naturalWidth / backingScale`).
    public static func stripColumnWidth(
        viewportWidth: CGFloat,
        maxWidth: CGFloat,
        naturalWidth: CGFloat?,
        backingScale: CGFloat
    ) -> CGFloat {
        let viewport = max(0, viewportWidth)
        let cap = max(1, maxWidth)
        let safeScale = (backingScale.isFinite && backingScale > 0) ? backingScale : 1.0
        let sharp: CGFloat
        if let naturalWidth, naturalWidth.isFinite, naturalWidth > 0 {
            sharp = naturalWidth / safeScale
        } else {
            sharp = .greatestFiniteMagnitude
        }
        let limited = viewport > 0 ? min(viewport, cap, sharp) : min(cap, sharp)
        return max(1, round(limited))
    }

    /// Prefetch the rendered virtual window plus `extra` pages on each end.
    public static func expandStripPrefetch(
        indexes: [Int],
        pageCount: Int,
        extra: Int = 2
    ) -> [Int] {
        guard !indexes.isEmpty, pageCount > 0 else { return [] }
        let sorted = indexes.sorted()
        let first = sorted[0]
        let last = sorted[sorted.count - 1]
        var set = Set(sorted)
        if extra > 0 {
            for d in 1...extra {
                if first - d >= 0 { set.insert(first - d) }
                if last + d < pageCount { set.insert(last + d) }
            }
        }
        return set.sorted()
    }

    /// Inclusive retention range for webtoon image eviction:
    /// keeps at least `margin` pages above the minimum visible index and below the maximum visible index.
    public static func retentionRange(
        visibleIndexes: [Int],
        fallbackCenter: Int,
        pageCount: Int,
        margin: Int = 4
    ) -> ClosedRange<Int>? {
        guard pageCount > 0 else { return nil }
        let safeMargin = max(0, margin)
        let loAnchor = visibleIndexes.min() ?? fallbackCenter
        let hiAnchor = visibleIndexes.max() ?? fallbackCenter
        let lower = max(0, loAnchor - safeMargin)
        let upper = min(pageCount - 1, hiAnchor + safeMargin)
        guard lower <= upper else { return nil }
        return lower...upper
    }
}
