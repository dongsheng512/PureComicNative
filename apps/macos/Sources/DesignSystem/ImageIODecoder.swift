import AppKit
import CryptoKit
import Darwin
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

public enum MemoryPressureHelper {
    /// Prompt libmalloc to return idle large/freed pages back to macOS.
    public static func reclaimMallocPages() {
        malloc_zone_pressure_relief(nil, 0)
    }
}

public enum ImageIODecoder {
    /// Read pixel dimensions via ImageIO header without decoding the full bitmap.
    /// Swaps width/height when EXIF orientation is 5..8.
    public static func readPixelSize(url: URL) -> CGSize? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options as CFDictionary) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = props[kCGImagePropertyPixelHeight] as? CGFloat else {
            return nil
        }

        if let orientation = props[kCGImagePropertyOrientation] as? UInt32,
           (5...8).contains(orientation) {
            return CGSize(width: height, height: width)
        }
        return CGSize(width: width, height: height)
    }

    /// Decode a CGImage downsampled to `maxPixelSize` using Apple ImageIO.
    /// Disables ImageIO/CoreGraphics global caching (`libcache`) by materializing
    /// into an owned `Data`-backed `CGImage` so evicted pages free immediately.
    /// When `compactGrayscale` is true, strictly monochrome images (no color or
    /// yellowed tint) are compacted to 8-bit grayscale (1 byte/px, 4× smaller).
    public static func decodeThumbnailCGImage(
        url: URL,
        maxPixelSize: CGFloat,
        compactGrayscale: Bool = true
    ) -> CGImage? {
        autoreleasepool {
            let sourceOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false
            ]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
                return nil
            }

            let clampedMax = max(64, Int(ceil(maxPixelSize)))
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCache: false,
                kCGImageSourceThumbnailMaxPixelSize: clampedMax
            ]

            guard let rawCG = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                return nil
            }
            return materializeOwnedCGImage(rawCG, compactGrayscale: compactGrayscale)
        }
    }

    /// Draw `cg` once into a caller-owned `Data`-backed `CGImage` so ImageIO / CoreGraphics
    /// cannot retain the bitmap in its process-wide `libcache` after eviction.
    public static func materializeOwnedCGImage(_ cg: CGImage, compactGrayscale: Bool = true) -> CGImage? {
        let width = cg.width
        let height = cg.height
        guard width > 0, height > 0 else { return nil }

        // Native monochrome input: decode straight into 8-bit grayscale Data.
        if compactGrayscale && (cg.bitsPerPixel <= 8 || cg.colorSpace?.model == .monochrome) {
            return renderGrayscaleOwned(cg, width: width, height: height)
        }

        // Single-pass decode into owned 32-bit BGRA Data (native Core Animation format).
        let rowBytes = width * 4
        let byteCount = rowBytes * height
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bgraInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        var bgraData = Data(count: byteCount)
        let drawn = bgraData.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: rowBytes,
                      space: srgb,
                      bitmapInfo: bgraInfo
                  ) else {
                return false
            }
            ctx.interpolationQuality = .none
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }

        // If strictly monochrome (e.g. grayscale manga saved as RGB JPEG), compact BGRA -> Gray8
        // in memory from the already-decoded buffer (zero extra ImageIO decode) and drop BGRA.
        if compactGrayscale && isStrictlyGrayscaleBGRA(bgraData, pixelCount: width * height, tolerance: 4) {
            let grayCount = width * height
            var grayData = Data(count: grayCount)
            bgraData.withUnsafeBytes { srcBuf in
                grayData.withUnsafeMutableBytes { dstBuf in
                    guard let src = srcBuf.bindMemory(to: UInt8.self).baseAddress,
                          let dst = dstBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                    for i in 0..<grayCount {
                        // BGRA layout: green channel at offset +1 is accurate luma for grayscale.
                        dst[i] = src[i * 4 + 1]
                    }
                }
            }
            let graySpace = CGColorSpaceCreateDeviceGray()
            guard let provider = CGDataProvider(data: grayData as CFData) else { return nil }
            return CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 8,
                bytesPerRow: width,
                space: graySpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        }

        guard let provider = CGDataProvider(data: bgraData as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: rowBytes,
            space: srgb,
            bitmapInfo: CGBitmapInfo(rawValue: bgraInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func renderGrayscaleOwned(_ cg: CGImage, width: Int, height: Int) -> CGImage? {
        let graySpace = CGColorSpaceCreateDeviceGray()
        var grayData = Data(count: width * height)
        let drawn = grayData.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width,
                      space: graySpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .none
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn, let provider = CGDataProvider(data: grayData as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: width,
            space: graySpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func isStrictlyGrayscaleBGRA(_ data: Data, pixelCount: Int, tolerance: Int) -> Bool {
        guard pixelCount > 0 else { return false }
        let step = max(1, pixelCount / 2048)
        return data.withUnsafeBytes { buf -> Bool in
            guard let ptr = buf.bindMemory(to: UInt8.self).baseAddress else { return false }
            var idx = 0
            while idx < pixelCount {
                let off = idx * 4
                let b = Int(ptr[off])
                let g = Int(ptr[off + 1])
                let r = Int(ptr[off + 2])
                if max(r, max(g, b)) - min(r, min(g, b)) > tolerance {
                    return false
                }
                idx += step
            }
            return true
        }
    }

    /// Decode an NSImage downsampled to `maxPixelSize` using Apple ImageIO.
    public static func decodeThumbnail(url: URL, maxPixelSize: CGFloat) -> NSImage? {
        guard let cgImage = decodeThumbnailCGImage(url: url, maxPixelSize: maxPixelSize) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}

@MainActor
public final class CoverImageCache {
    public static let shared = CoverImageCache()

    private final class EvictionTracker: NSObject, NSCacheDelegate {
        private let lock = NSLock()
        private var costBytes: Int = 0

        var totalCostBytes: Int {
            lock.lock()
            defer { lock.unlock() }
            return costBytes
        }

        func add(_ cost: Int) {
            lock.lock()
            costBytes = max(0, costBytes + cost)
            lock.unlock()
        }

        func reset() {
            lock.lock()
            costBytes = 0
            lock.unlock()
        }

        func cache(_ cache: NSCache<AnyObject, AnyObject>, willEvictObject obj: Any) {
            guard let img = obj as? NSImage else { return }
            let cost = CoverImageCache.imageCost(img)
            lock.lock()
            costBytes = max(0, costBytes - cost)
            lock.unlock()
        }
    }

    private let cache = NSCache<NSString, NSImage>()
    private let tracker = EvictionTracker()

    private init() {
        cache.countLimit = 100
        cache.totalCostLimit = 32 * 1024 * 1024
        cache.delegate = tracker
    }

    public var estimatedCostBytes: Int {
        tracker.totalCostBytes
    }

    public func image(forKey key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    public func insert(_ image: NSImage, forKey key: String) {
        let cost = Self.imageCost(image)
        if let existing = cache.object(forKey: key as NSString) {
            tracker.add(-Self.imageCost(existing))
        }
        cache.setObject(image, forKey: key as NSString, cost: cost)
        tracker.add(cost)
    }

    public func removeAll() {
        cache.removeAllObjects()
        tracker.reset()
        MemoryPressureHelper.reclaimMallocPages()
    }

    nonisolated private static func imageCost(_ image: NSImage) -> Int {
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return cg.bytesPerRow * cg.height
        }
        return max(1, Int(image.size.width * image.size.height * 4))
    }

    public static func cacheKey(path: String, len: UInt64?, mtime: UInt64?, maxPixelSize: Int) -> String {
        "\(path)|\(len ?? 0)|\(mtime ?? 0)|\(maxPixelSize)"
    }
}

public final class CoverDiskCache: Sendable {
    public static let shared = CoverDiskCache()

    public let directoryURL: URL
    public let maxEntries: Int
    public let pruneEvery: Int
    public let pruneDebounceSeconds: TimeInterval

    private final class PruneState: @unchecked Sendable {
        var writesSincePrune: Int = 0
        var pendingWorkItem: DispatchWorkItem?
        var isPruningQueued: Bool = false
    }

    private let stateLock = NSLock()
    private let pruneLock = NSLock()
    private let pruneQueue = DispatchQueue(label: "app.comic.enhance.cover-cache-prune", qos: .utility)
    private let pruneState = PruneState()

    public init(
        directoryURL: URL? = nil,
        maxEntries: Int = 250,
        pruneEvery: Int = 30,
        pruneDebounceSeconds: TimeInterval = 3.0
    ) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            let bundleId = Bundle.main.bundleIdentifier == "app.comic.enhance"
                ? "app.comic.enhance"
                : "app.comic.enhance.dev"
            self.directoryURL = caches
                .appendingPathComponent(bundleId, isDirectory: true)
                .appendingPathComponent("cover-thumbs", isDirectory: true)
        }
        self.maxEntries = max(1, maxEntries)
        self.pruneEvery = max(1, pruneEvery)
        self.pruneDebounceSeconds = max(0.05, pruneDebounceSeconds)
    }

    deinit {
        stateLock.lock()
        pruneState.pendingWorkItem?.cancel()
        pruneState.pendingWorkItem = nil
        stateLock.unlock()
    }

    public func fileURL(forKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return directoryURL.appendingPathComponent("\(hex).heic")
    }

    public func loadCGImage(forKey key: String, maxPixelSize: CGFloat) -> CGImage? {
        let url = fileURL(forKey: key)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return ImageIODecoder.decodeThumbnailCGImage(url: url, maxPixelSize: maxPixelSize)
    }

    public func store(_ cgImage: CGImage, forKey key: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let url = fileURL(forKey: key)

        let typeId = UTType.heic.identifier as CFString
        let dest = CGImageDestinationCreateWithURL(url as CFURL, typeId, 1, nil)
            ?? CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        guard let dest else { return }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.82]
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        if CGImageDestinationFinalize(dest) {
            schedulePrune()
        }
    }

    private func schedulePrune() {
        let shouldDispatchNow: Bool
        let debounceItem: DispatchWorkItem?

        stateLock.lock()
        pruneState.pendingWorkItem?.cancel()
        pruneState.pendingWorkItem = nil
        pruneState.writesSincePrune += 1
        if pruneState.writesSincePrune >= pruneEvery {
            pruneState.writesSincePrune = 0
            if pruneState.isPruningQueued {
                shouldDispatchNow = false
            } else {
                pruneState.isPruningQueued = true
                shouldDispatchNow = true
            }
            debounceItem = nil
        } else {
            shouldDispatchNow = false
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                self.pruneState.writesSincePrune = 0
                self.pruneState.pendingWorkItem = nil
                guard !self.pruneState.isPruningQueued else {
                    self.stateLock.unlock()
                    return
                }
                self.pruneState.isPruningQueued = true
                self.stateLock.unlock()

                self.runQueuedPrune()
            }
            pruneState.pendingWorkItem = item
            debounceItem = item
        }
        stateLock.unlock()

        if shouldDispatchNow {
            pruneQueue.async { [weak self] in
                self?.runQueuedPrune()
            }
        } else if let debounceItem {
            pruneQueue.asyncAfter(deadline: .now() + pruneDebounceSeconds, execute: debounceItem)
        }
    }

    private func runQueuedPrune() {
        stateLock.lock()
        pruneState.isPruningQueued = false
        stateLock.unlock()
        pruneIfNeeded()
    }

    public func pruneIfNeeded() {
        pruneLock.lock()
        defer { pruneLock.unlock() }

        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), urls.count > maxEntries else {
            return
        }
        let sorted = urls.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }
        let overflow = sorted.count - maxEntries
        for url in sorted.prefix(overflow) {
            try? fm.removeItem(at: url)
        }
    }
}

public struct AsyncCoverImage: View {
    private let path: String?
    private let cacheKey: String
    private let maxPixelSize: CGFloat
    private let placeholderTitle: String

    @State private var loadedImage: NSImage?
    @State private var loadedKey: String = ""

    public init(
        path: String?,
        coverLen: UInt64? = nil,
        coverMtime: UInt64? = nil,
        maxPixelSize: CGFloat = 480,
        placeholderTitle: String = ""
    ) {
        self.path = path
        self.maxPixelSize = maxPixelSize
        self.placeholderTitle = placeholderTitle
        let initialKey: String
        let initialImage: NSImage?
        if let path, !path.isEmpty {
            let key = CoverImageCache.cacheKey(
                path: path,
                len: coverLen,
                mtime: coverMtime,
                maxPixelSize: Int(maxPixelSize)
            )
            self.cacheKey = key
            initialImage = CoverImageCache.shared.image(forKey: key)
            initialKey = initialImage != nil ? key : ""
        } else {
            self.cacheKey = ""
            initialImage = nil
            initialKey = ""
        }
        _loadedImage = State(initialValue: initialImage)
        _loadedKey = State(initialValue: initialKey)
    }

    private var displayedImage: NSImage? {
        guard !cacheKey.isEmpty else { return nil }
        if loadedKey == cacheKey, let loadedImage {
            return loadedImage
        }
        return CoverImageCache.shared.image(forKey: cacheKey)
    }

    public var body: some View {
        Color.clear
            .overlay {
                if let img = displayedImage {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFill()
                } else {
                    ZStack {
                        LinearGradient(
                            colors: [Color.secondary.opacity(0.18), Color.secondary.opacity(0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        VStack(spacing: 6) {
                            Image(systemName: "book.closed")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                            if !placeholderTitle.isEmpty {
                                Text(placeholderTitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 8)
                            }
                        }
                    }
                }
            }
            .clipped()
            .onChange(of: cacheKey) { _, newKey in
                syncFromMemoryCache(forKey: newKey)
            }
            .task(id: cacheKey) {
                await loadIfNeeded()
            }
    }

    @MainActor
    private func syncFromMemoryCache(forKey key: String) {
        guard !key.isEmpty else {
            loadedImage = nil
            loadedKey = ""
            return
        }
        if let cached = CoverImageCache.shared.image(forKey: key) {
            loadedImage = cached
            loadedKey = key
        } else if loadedKey != key {
            loadedImage = nil
            loadedKey = ""
        }
    }

    @MainActor
    private func loadIfNeeded() async {
        guard let path, !path.isEmpty, !cacheKey.isEmpty else {
            loadedImage = nil
            loadedKey = ""
            return
        }
        let key = cacheKey
        if loadedKey == key && loadedImage != nil {
            return
        }
        if let cached = CoverImageCache.shared.image(forKey: key) {
            loadedImage = cached
            loadedKey = key
            return
        }
        let targetMax = maxPixelSize
        let cg = await Task.detached(priority: .utility) { () -> CGImage? in
            if let diskHit = CoverDiskCache.shared.loadCGImage(forKey: key, maxPixelSize: targetMax) {
                return diskHit
            }
            let url = URL(fileURLWithPath: path)
            guard let decoded = ImageIODecoder.decodeThumbnailCGImage(url: url, maxPixelSize: targetMax) else {
                return nil
            }
            CoverDiskCache.shared.store(decoded, forKey: key)
            return decoded
        }.value
        guard !Task.isCancelled, key == cacheKey, let cg else { return }
        let nsImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        CoverImageCache.shared.insert(nsImage, forKey: key)
        loadedImage = nsImage
        loadedKey = key
    }
}
