import Foundation

public struct DaemonRpcError: Error, LocalizedError, Codable, Sendable, Equatable {
    public let code: String
    public let message: String
    public let detail: String?

    public init(code: String, message: String, detail: String? = nil) {
        self.code = code
        self.message = message
        self.detail = detail
    }

    public var errorDescription: String? {
        if let detail, !detail.isEmpty {
            return "[\(code)] \(message) (\(detail))"
        }
        return "[\(code)] \(message)"
    }
}

public enum DaemonProtocol {
    public static let supportedVersion: Int = 1
}

public enum DaemonClientError: Error, LocalizedError, Sendable, Equatable {
    case binaryNotFound(String)
    case notRunning
    case processExited(Int32)
    case timedOut(method: String, seconds: TimeInterval)
    case invalidResponse(String)
    case protocolVersionMismatch(expected: Int, actual: Int)
    case rpc(DaemonRpcError)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound(let msg):
            return "找不到 purecomic-daemon: \(msg)"
        case .notRunning:
            return "purecomic-daemon 未运行"
        case .processExited(let status):
            return "purecomic-daemon 意外退出 (exit \(status))"
        case .timedOut(let method, let seconds):
            return "守护进程响应超时 (\(method)，超过 \(Int(max(1, seconds.rounded()))) 秒)"
        case .invalidResponse(let msg):
            return "无效的守护进程响应: \(msg)"
        case .protocolVersionMismatch(let expected, let actual):
            return "守护进程协议版本不兼容 (期望 v\(expected)，实际 v\(actual))，请重新编译或更新应用"
        case .rpc(let err):
            return err.errorDescription
        }
    }
}

public struct PingResult: Codable, Sendable, Equatable {
    public let pong: Bool
    public let protocolVersion: Int
    public let pid: Int32
}

public struct LibraryEntry: Codable, Sendable, Identifiable, Equatable, Hashable {
    public let id: String
    public let path: String
    public let kind: String
    public let title: String
    public let pageCount: UInt32
    public let coverPath: String?
    public let coverLen: UInt64?
    public let coverMtime: UInt64?
    public let lastReadPage: UInt32
    public let addedAt: String
    public let lastOpenedAt: String?
    public let jobId: String?
    public let enhanceState: String
    public let outputPath: String?
    public let missing: Bool
    public let offlineReason: String?
    public let starred: Bool
    public let tags: [String]
    public let readSeconds: UInt64

    public init(
        id: String,
        path: String,
        kind: String,
        title: String,
        pageCount: UInt32,
        coverPath: String? = nil,
        coverLen: UInt64? = nil,
        coverMtime: UInt64? = nil,
        lastReadPage: UInt32 = 0,
        addedAt: String,
        lastOpenedAt: String? = nil,
        jobId: String? = nil,
        enhanceState: String = "none",
        outputPath: String? = nil,
        missing: Bool = false,
        offlineReason: String? = nil,
        starred: Bool = false,
        tags: [String] = [],
        readSeconds: UInt64 = 0
    ) {
        self.id = id
        self.path = path
        self.kind = kind
        self.title = title
        self.pageCount = pageCount
        self.coverPath = coverPath
        self.coverLen = coverLen
        self.coverMtime = coverMtime
        self.lastReadPage = lastReadPage
        self.addedAt = addedAt
        self.lastOpenedAt = lastOpenedAt
        self.jobId = jobId
        self.enhanceState = enhanceState
        self.outputPath = outputPath
        self.missing = missing
        self.offlineReason = offlineReason
        self.starred = starred
        self.tags = tags
        self.readSeconds = readSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case path
        case kind
        case title
        case pageCount
        case coverPath
        case coverLen
        case coverMtime
        case lastReadPage
        case addedAt
        case lastOpenedAt
        case jobId
        case enhanceState
        case outputPath
        case missing
        case offlineReason
        case starred
        case tags
        case readSeconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.path = try container.decode(String.self, forKey: .path)
        self.kind = try container.decode(String.self, forKey: .kind)
        self.title = try container.decode(String.self, forKey: .title)
        self.pageCount = try container.decode(UInt32.self, forKey: .pageCount)
        self.coverPath = try container.decodeIfPresent(String.self, forKey: .coverPath)
        self.coverLen = try container.decodeIfPresent(UInt64.self, forKey: .coverLen)
        self.coverMtime = try container.decodeIfPresent(UInt64.self, forKey: .coverMtime)
        self.lastReadPage = try container.decodeIfPresent(UInt32.self, forKey: .lastReadPage) ?? 0
        self.addedAt = try container.decode(String.self, forKey: .addedAt)
        self.lastOpenedAt = try container.decodeIfPresent(String.self, forKey: .lastOpenedAt)
        self.jobId = try container.decodeIfPresent(String.self, forKey: .jobId)
        self.enhanceState = try container.decodeIfPresent(String.self, forKey: .enhanceState) ?? "none"
        self.outputPath = try container.decodeIfPresent(String.self, forKey: .outputPath)
        self.missing = try container.decodeIfPresent(Bool.self, forKey: .missing) ?? false
        self.offlineReason = try container.decodeIfPresent(String.self, forKey: .offlineReason)
        self.starred = try container.decodeIfPresent(Bool.self, forKey: .starred) ?? false
        self.tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        self.readSeconds = try container.decodeIfPresent(UInt64.self, forKey: .readSeconds) ?? 0
    }
}

public struct LibraryCollection: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let title: String
    public let entryIds: [String]
    public let coverEntryId: String?

    public init(
        id: String,
        title: String,
        entryIds: [String],
        coverEntryId: String? = nil
    ) {
        self.id = id
        self.title = title
        self.entryIds = entryIds
        self.coverEntryId = coverEntryId
    }
}

public struct LibraryIndex: Codable, Sendable, Equatable {
    public let entries: [LibraryEntry]
    public let collections: [LibraryCollection]
}

public struct LibraryScanCandidate: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: String { path }
    public let path: String
    public let title: String
    public let kind: String
    public let alreadyInLibrary: Bool
}

public struct LibraryScanPreview: Codable, Sendable, Identifiable, Equatable {
    public var id: String { root }
    public let root: String
    public let truncated: Bool
    public let candidates: [LibraryScanCandidate]
}

public struct LibraryScanResult: Codable, Sendable, Equatable {
    public let added: UInt32
    public let updated: UInt32
    public let existed: UInt32
    public let skipped: UInt32
    public let failed: UInt32
    public let titles: [String]
    public let message: String
}

public struct ValidatedPathResult: Codable, Sendable, Equatable {
    public let path: String
}

public struct EngineModelInfo: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let label: String
}

public struct EngineInfo: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let label: String
    public let available: Bool
    public let detail: String
    public let scales: [UInt8]
    public let models: [EngineModelInfo]
}

public struct ReaderPageMeta: Codable, Sendable, Identifiable, Equatable {
    public var id: UInt32 { index }
    public let index: UInt32
    public let name: String
    public let status: String
    public let kind: String
}

public struct ReaderState: Codable, Sendable, Equatable {
    public let jobId: String?
    public let source: String
    public let title: String
    public let pageCount: UInt32
    public let jobState: String?
    public let pagesDone: UInt32
    public let pages: [ReaderPageMeta]
}

public struct ReaderPageFile: Codable, Sendable, Equatable {
    public let index: UInt32
    public let name: String
    public let kind: String
    public let path: String
}

public struct EnhanceOptionsDto: Codable, Sendable, Equatable {
    public var preset: String?
    public var scale: UInt8?
    public var noiseLevel: Int8?
    public var tta: Bool?
    public var gpuId: Int32?
    public var engine: String?
    public var cuganModel: String?
    public var hybridBw: Bool?

    public init(
        preset: String? = nil,
        scale: UInt8? = nil,
        noiseLevel: Int8? = nil,
        tta: Bool? = nil,
        gpuId: Int32? = nil,
        engine: String? = nil,
        cuganModel: String? = nil,
        hybridBw: Bool? = nil
    ) {
        self.preset = preset
        self.scale = scale
        self.noiseLevel = noiseLevel
        self.tta = tta
        self.gpuId = gpuId
        self.engine = engine
        self.cuganModel = cuganModel
        self.hybridBw = hybridBw
    }
}

public struct JobProgressEvent: Codable, Sendable, Equatable {
    public let jobId: String
    public let stage: String
    public let pagesDone: UInt32
    public let pagesTotal: UInt32
    public let currentPage: String?
    public let etaSec: UInt64?
    public let message: String?
}

public struct DaemonReadyPayload: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let pid: Int32
}

public struct OkResult: Codable, Sendable, Equatable {
    public let ok: Bool
}

public struct EnhanceCacheStats: Codable, Sendable, Equatable {
    public let bytes: UInt64
    public let files: UInt32
    public let maxBytes: UInt64
    public let maxFiles: UInt32
}

public struct EnhanceCacheClearResult: Codable, Sendable, Equatable {
    public let removed: UInt32
    public let bytesFreed: UInt64
}

// MARK: - Whole-Book Jobs, Preview, Cache & Diagnostics

public struct OutputOptionsDto: Codable, Sendable, Equatable {
    public var dir: String
    public var container: String
    public var imageFormat: String
    public var jpegQuality: UInt8?
    public var webpQuality: UInt8?
    public var naming: String?
    public var outputMaxSide: UInt32?

    public init(
        dir: String,
        container: String = "cbz",
        imageFormat: String = "jpeg",
        jpegQuality: UInt8? = 92,
        webpQuality: UInt8? = nil,
        naming: String? = nil,
        outputMaxSide: UInt32? = 3200
    ) {
        self.dir = dir
        self.container = container
        self.imageFormat = imageFormat
        self.jpegQuality = jpegQuality
        self.webpQuality = webpQuality
        self.naming = naming
        self.outputMaxSide = outputMaxSide
    }
}

public struct EnhanceDto: Codable, Sendable, Equatable {
    public var scale: UInt8?
    public var noiseLevel: Int8?
    public var tileSize: UInt32?
    public var tta: Bool?
    public var gpuId: Int32?
    public var cuganModel: String?

    public init(
        scale: UInt8? = nil,
        noiseLevel: Int8? = nil,
        tileSize: UInt32? = nil,
        tta: Bool? = nil,
        gpuId: Int32? = nil,
        cuganModel: String? = nil
    ) {
        self.scale = scale
        self.noiseLevel = noiseLevel
        self.tileSize = tileSize
        self.tta = tta
        self.gpuId = gpuId
        self.cuganModel = cuganModel
    }
}

public struct CreateJobRequest: Codable, Sendable, Equatable {
    public var source: String
    public var engine: String?
    public var preset: String
    public var output: OutputOptionsDto
    public var enhance: EnhanceDto

    public init(
        source: String,
        engine: String?,
        preset: String = "balanced",
        output: OutputOptionsDto,
        enhance: EnhanceDto
    ) {
        self.source = source
        self.engine = engine
        self.preset = preset
        self.output = output
        self.enhance = enhance
    }
}

public struct CreateJobResult: Codable, Sendable, Equatable {
    public let jobId: String
    public let resumed: Bool
    public let pagesDone: UInt32
    public let pagesTotal: UInt32
    public let nextPage: UInt32
    public let actualScale: UInt8
    public let actualNoise: Int8
    public let actualCuganModel: String
}

public struct ResumeHint: Codable, Sendable, Equatable {
    public let jobId: String
    public let pagesDone: UInt32
    public let pagesTotal: UInt32
    public let nextPage: UInt32
    public let source: String
    public let message: String
}

public struct JobStatus: Codable, Sendable, Identifiable, Equatable {
    public var id: String { jobId }
    public let jobId: String
    public var state: String
    public let source: String
    public let outputPath: String?
    public var pagesDone: UInt32
    public var pagesTotal: UInt32
    public var stage: String?
    public var etaSec: UInt64?
    public let error: DaemonRpcError?
    public var message: String?
}

public struct ClearFinishedJobsResult: Codable, Sendable, Equatable {
    public let removed: UInt32
}

public struct ValidateResult: Codable, Sendable, Equatable {
    public let kind: String
    public let pageCount: UInt32
    public let hasComicInfo: Bool
    public let warnings: [String]
    public let pageNames: [String]
}

public struct DiskEstimate: Codable, Sendable, Equatable {
    public let estimateBytes: UInt64
    public let outputBytes: UInt64
    public let freeBytes: UInt64
    public let ok: Bool
    public let pageCount: UInt32
    public let message: String?
}

public struct GpuInfo: Codable, Sendable, Identifiable, Equatable {
    public let id: Int32
    public let name: String
    public let isCpu: Bool
}

public struct EngineStatus: Codable, Sendable, Equatable {
    public let id: String
    public let available: Bool
    public let detail: String
    public let version: String?
    public let threads: String?
    public let mode: String?
    public let isMock: Bool?
}

public struct PreviewResult: Codable, Sendable, Equatable {
    public let pageIndex: UInt32
    public let pageName: String
    public let beforeDataUrl: String
    public let afterDataUrl: String
    public let widthBefore: UInt32
    public let heightBefore: UInt32
    public let widthAfter: UInt32
    public let heightAfter: UInt32
    public let engine: String
}

public enum CacheGroupId: String, CaseIterable, Identifiable, Codable, Sendable {
    case mobi
    case reader
    case readerEnhance
    case covers
    case jobs

    public var id: String { rawValue }
}

public struct CacheGroupStats: Codable, Sendable, Identifiable, Equatable {
    public let id: CacheGroupId
    public let kind: String
    public let bytes: UInt64
    public let files: UInt64
    public let entries: UInt32
    public let reclaimBytes: UInt64
    public let reclaimFiles: UInt64
    public let capBytes: UInt64?
    public let capEntries: UInt32?
    public let busy: Bool
}

public struct CacheOverview: Codable, Sendable, Equatable {
    public let groups: [CacheGroupStats]
    public let totalBytes: UInt64
    public let reclaimableBytes: UInt64
    public let freeBytes: UInt64?
}

public struct CacheClearResult: Codable, Sendable, Equatable {
    public let removed: UInt32
    public let bytesFreed: UInt64
}

public struct CacheEntry: Codable, Sendable, Identifiable, Equatable {
    public var id: String { key }
    public let key: String
    public let bookId: String?
    public let title: String?
    public let source: String?
    public let sourceMissing: Bool
    public let bytes: UInt64
    public let files: UInt64
    public let reclaimBytes: UInt64
    public let lastUsed: Int64?
}

public struct BookCachePart: Codable, Sendable, Identifiable, Equatable {
    public var id: String { "\(group.rawValue):\(key)" }
    public let group: CacheGroupId
    public let key: String
    public let bytes: UInt64
    public let files: UInt64
    public let reclaimBytes: UInt64
    public let lastUsed: Int64?
    public let busy: Bool
}

public struct BookCacheEntry: Codable, Sendable, Identifiable, Equatable {
    public var id: String { key }
    public let key: String
    public let bookId: String?
    public let title: String?
    public let source: String?
    public let sourceMissing: Bool
    public let bytes: UInt64
    public let files: UInt64
    public let reclaimBytes: UInt64
    public let busy: Bool
    public let lastUsed: Int64?
    public let parts: [BookCachePart]
}

public struct CachePartRef: Codable, Sendable, Equatable {
    public let group: CacheGroupId
    public let key: String

    public init(group: CacheGroupId, key: String) {
        self.group = group
        self.key = key
    }
}

public struct DoctorReport: Codable, Sendable, Equatable {
    public let appVersion: String
    public let engine: EngineStatus
    public let gpus: [GpuInfo]
    public let workRoot: String
    public let useMockEngine: Bool
    public let os: String
    public let arch: String
    public let freeWorkBytes: UInt64?
    public let jobsOnDisk: UInt32
    public let timestamp: String
    public let hostTarget: String
    public let waifu2xBinary: String?
    public let waifu2xModels: String?
    public let waifu2xBundleFound: Bool
    public let enhanceMode: String
    public let waifu2xJobs: String
    public let extractConcurrency: Int
    public let unrarBinary: String?
    public let unrarFound: Bool
}

public struct DiagnosticsExportResult: Codable, Sendable, Equatable {
    public let zipPath: String
}

public enum DaemonEvent: Sendable, Equatable {
    case ready(DaemonReadyPayload)
    case progress(JobProgressEvent)
    case crashed(status: Int32)
    case restarted(pid: Int32)
}
