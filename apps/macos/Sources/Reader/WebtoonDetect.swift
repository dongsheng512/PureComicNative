import Foundation

public enum WebtoonDetect {
    /// Return a chapter number parsed from the last matching path segment.
    public static func chapterIndexFromName(_ name: String) -> Int? {
        let normalized = name.replacingOccurrences(of: "\\", with: "/")
        let segments = normalized.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var result: Int?

        let segmentPatterns = [
            "^chapter[-_ ]?(\\d+)$",
            "^ch[-_ ]?(\\d+)$",
            "^话[-_ ]?(\\d+)$",
            "^第(\\d+)[话話]$"
        ]

        for (index, raw) in segments.enumerated() {
            let segment = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            var matchedNumber: Int?

            for pattern in segmentPatterns {
                if let n = firstCaptureInt(in: segment, pattern: pattern) {
                    matchedNumber = n
                    break
                }
            }

            if matchedNumber == nil, index == segments.count - 1 {
                matchedNumber = firstCaptureInt(in: segment, pattern: "第(\\d+)[话話]")
            }

            if let matchedNumber {
                result = matchedNumber
            }
        }
        return result
    }

    /// Suggest vertical reading for books without an explicit view preference.
    public static func shouldDefaultWebtoon(pageNames: [String]) -> Bool {
        guard pageNames.count >= 8 else { return false }
        let sample = samplePages(pageNames)
        let parsed = sample.compactMap { chapterIndexFromName($0) }
        guard Double(parsed.count) / Double(sample.count) >= 0.5 else { return false }

        var counts: [Int: Int] = [:]
        for index in parsed {
            counts[index, default: 0] += 1
        }
        return counts.count >= 2 || (counts.values.max() ?? 0) >= 8
    }

    private static func samplePages(_ pages: [String]) -> [String] {
        if pages.count <= 24 { return pages }
        var sample = Array(pages.prefix(24))
        let remaining = pages.count - 24
        let extraCount = min(24, remaining)
        for i in 0..<extraCount {
            let offset = extraCount == 1 ? 0 : (i * (remaining - 1)) / (extraCount - 1)
            sample.append(pages[24 + offset])
        }
        return sample
    }

    private static func firstCaptureInt(in text: String, pattern: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges >= 2,
              let captureRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return Int(text[captureRange])
    }
}
