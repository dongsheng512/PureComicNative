import AppKit
import DaemonClient
import DesignSystem
import Foundation
import ImageIO

public enum EnhanceFormatters {
    public static func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    public static func formatEta(_ seconds: UInt64?) -> String {
        guard let sec = seconds else { return "估算中" }
        if sec < 60 {
            return "\(sec) 秒"
        }
        let mins = sec / 60
        let remSec = sec % 60
        if mins < 60 {
            return String(format: "%d 分 %02d 秒", mins, remSec)
        }
        let hours = mins / 60
        let remMin = mins % 60
        return String(format: "%d 小时 %02d 分", hours, remMin)
    }

    public static func jobStateLabel(_ state: String) -> String {
        switch state {
        case "pending", "queued": return "排队中"
        case "validating": return "校验中"
        case "extracting": return "解包中"
        case "running", "enhancing": return "增强中"
        case "packing", "exporting": return "打包中"
        case "done", "completed": return "已完成"
        case "failed": return "失败"
        case "cancelled": return "已取消"
        default: return state
        }
    }

    public static func isJobActive(_ state: String) -> Bool {
        switch state {
        case "done", "completed", "failed", "cancelled":
            return false
        default:
            return true
        }
    }

    public static func queuePosition(for jobId: String, in jobs: [JobStatus]) -> Int? {
        let queued = jobs.filter { $0.state == "pending" || $0.state == "queued" }
        guard let idx = queued.firstIndex(where: { $0.jobId == jobId }) else { return nil }
        return idx + 1
    }

    public static func jobBadgeText(for job: JobStatus, in jobs: [JobStatus]) -> String {
        if let pos = queuePosition(for: job.jobId, in: jobs) {
            return "排队 #\(pos)"
        }
        return jobStateLabel(job.stage ?? job.state)
    }

    public static func cacheGroupLabel(_ id: CacheGroupId) -> String {
        switch id {
        case .mobi: return "MOBI / AZW3 解包缓存"
        case .reader: return "阅读器原始页缓存"
        case .readerEnhance: return "阅读器 AI 增强缓存"
        case .covers: return "书库封面缩略图"
        case .jobs: return "整本增强任务目录"
        }
    }

    public static func cacheGroupDescription(_ id: CacheGroupId) -> String {
        switch id {
        case .mobi: return "电子书临时展开图片，清理后下次打开自动重建"
        case .reader: return "压缩包阅读解压页缓存，清理后按需重新解压"
        case .readerEnhance: return "阅读器实时 Core ML 增强产物"
        case .covers: return "仅回收已从书库移除的孤儿封面"
        case .jobs: return "仅回收已完成/失败/取消的任务中间目录"
        }
    }

    public static func decodeDataURLCGImage(_ dataUrl: String) -> CGImage? {
        autoreleasepool {
            guard let comma = dataUrl.firstIndex(of: ",") else { return nil }
            let base64Str = String(dataUrl[dataUrl.index(after: comma)...])
            guard let data = Data(base64Encoded: base64Str) else { return nil }
            let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
            let decodeOpts: [CFString: Any] = [
                kCGImageSourceShouldCache: true,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let source = CGImageSourceCreateWithData(data as CFData, srcOpts as CFDictionary) else {
                return nil
            }
            return CGImageSourceCreateImageAtIndex(source, 0, decodeOpts as CFDictionary)
        }
    }

    public static func decodeDataURLImage(_ dataUrl: String) -> NSImage? {
        guard let cg = decodeDataURLCGImage(dataUrl) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}
