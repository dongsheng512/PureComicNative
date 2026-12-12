import AppKit
import Foundation
import ImageIO
import SwiftUI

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
    public static func decodeThumbnailCGImage(url: URL, maxPixelSize: CGFloat) -> CGImage? {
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
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: clampedMax
        ]

        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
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

    private let cache = NSCache<NSString, NSImage>()

    private init() {
        cache.countLimit = 200
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    public func image(forKey key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    public func insert(_ image: NSImage, forKey key: String) {
        let cost: Int
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            cost = cg.bytesPerRow * cg.height
        } else {
            cost = max(1, Int(image.size.width * image.size.height * 4))
        }
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    public static func cacheKey(path: String, len: UInt64?, mtime: UInt64?, maxPixelSize: Int) -> String {
        "\(path)|\(len ?? 0)|\(mtime ?? 0)|\(maxPixelSize)"
    }
}

public struct AsyncCoverImage: View {
    private let path: String?
    private let cacheKey: String
    private let maxPixelSize: CGFloat
    private let placeholderTitle: String

    @State private var loadedImage: NSImage?
    @State private var didAttempt = false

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
        if let path {
            self.cacheKey = CoverImageCache.cacheKey(
                path: path,
                len: coverLen,
                mtime: coverMtime,
                maxPixelSize: Int(maxPixelSize)
            )
        } else {
            self.cacheKey = ""
        }
    }

    public var body: some View {
        Color.clear
            .overlay {
                if let img = loadedImage {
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
            .task(id: cacheKey) {
                await loadIfNeeded()
            }
    }

    @MainActor
    private func loadIfNeeded() async {
        guard let path, !path.isEmpty else {
            loadedImage = nil
            return
        }
        if let cached = CoverImageCache.shared.image(forKey: cacheKey) {
            loadedImage = cached
            return
        }
        if didAttempt && loadedImage != nil {
            return
        }
        didAttempt = true
        let targetMax = maxPixelSize
        let cg = await Task.detached(priority: .utility) {
            let url = URL(fileURLWithPath: path)
            return ImageIODecoder.decodeThumbnailCGImage(url: url, maxPixelSize: targetMax)
        }.value
        guard !Task.isCancelled, let cg else { return }
        let nsImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        CoverImageCache.shared.insert(nsImage, forKey: cacheKey)
        loadedImage = nsImage
    }
}
