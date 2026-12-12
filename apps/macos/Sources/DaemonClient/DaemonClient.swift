import Darwin
import Foundation
import OSLog

struct RpcRequestEnvelope<Params: Encodable>: Encodable {
    let id: UInt64
    let method: String
    let params: Params
}

struct EmptyParams: Encodable {}

struct AddPathParams: Encodable {
    let path: String
}

struct RemoveEntryParams: Encodable {
    let id: String
}

struct PreviewScanParams: Encodable {
    let root: String
}

struct ImportPathsParams: Encodable {
    let paths: [String]
}

struct TouchLibraryParams: Encodable {
    let path: String
    let page: UInt32?
}

struct CreateCollectionParams: Encodable {
    let title: String
    let entryIds: [String]
}

struct CollectionAddEntriesParams: Encodable {
    let id: String
    let entryIds: [String]
}

struct CollectionRemoveEntryParams: Encodable {
    let id: String
    let entryId: String
}

struct CollectionMoveEntryParams: Encodable {
    let id: String
    let entryId: String
    let delta: Int32
}

struct CollectionRenameParams: Encodable {
    let id: String
    let title: String
}

struct CollectionDissolveParams: Encodable {
    let id: String
}

struct ValidateExternalOpenPathParams: Encodable {
    let path: String
}

struct JobIdParams: Encodable {
    let jobId: String
}

struct PathParams: Encodable {
    let path: String
}

struct EstimateDiskUsageParams: Encodable {
    let path: String
    let scale: UInt8
    let engine: String?
    let imageFormat: String?
    let outputDir: String?
    let jpegQuality: UInt8?
    let outputMaxSide: UInt32?
}

struct PreviewPageParams: Encodable {
    let source: String
    let pageIndex: UInt32
    let options: EnhanceOptionsDto?
}

struct CacheGroupParams: Encodable {
    let id: CacheGroupId
}

struct CacheEntryParams: Encodable {
    let id: CacheGroupId
    let key: String
}

struct CacheBookPartsParams: Encodable {
    let parts: [CachePartRef]
}

struct ReaderStateParams: Encodable {
    let jobId: String?
    let source: String?
}

struct PreparePagesParams: Encodable {
    let jobId: String?
    let source: String?
    let pageIndexes: [UInt32]
    let preferOriginal: Bool
}

struct EnhancePagesParams: Encodable {
    let source: String?
    let jobId: String?
    let pageIndexes: [UInt32]
    let options: EnhanceOptionsDto?
}

struct PreheatParams: Encodable {
    let options: EnhanceOptionsDto?
}

private struct RawFrameHeader: Decodable {
    let id: UInt64?
    let event: String?
    let error: DaemonRpcError?
}

struct RawResponseEnvelope<ResultType: Decodable>: Decodable {
    let id: UInt64
    let result: ResultType?
    let error: DaemonRpcError?
}

struct RawEventEnvelope<Payload: Decodable>: Decodable {
    let event: String
    let payload: Payload
}

private final class PipeLineStream: @unchecked Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "app.comic.enhance.dev.pipe-line-reader")
    private var buffer = Data()

    let lines: AsyncStream<String>

    init(handle: FileHandle) {
        self.handle = handle
        var cont: AsyncStream<String>.Continuation?
        self.lines = AsyncStream { c in
            cont = c
        }
        let continuation = cont!

        handle.readabilityHandler = { [weak self] fh in
            let chunk = fh.availableData
            guard let self else {
                fh.readabilityHandler = nil
                continuation.finish()
                return
            }
            self.queue.async {
                if chunk.isEmpty {
                    fh.readabilityHandler = nil
                    if !self.buffer.isEmpty,
                       let tail = String(data: self.buffer, encoding: .utf8) {
                        continuation.yield(tail)
                        self.buffer.removeAll()
                    }
                    continuation.finish()
                    return
                }
                self.buffer.append(chunk)
                while let nlIndex = self.buffer.firstIndex(of: 0x0A) {
                    let lineData = self.buffer[..<nlIndex]
                    let nextIndex = self.buffer.index(after: nlIndex)
                    self.buffer.removeSubrange(..<nextIndex)
                    if let line = String(data: lineData, encoding: .utf8) {
                        continuation.yield(line)
                    }
                }
            }
        }
    }

    func stop() {
        handle.readabilityHandler = nil
    }
}

public actor DaemonClient {
    private let explicitBinaryURL: URL?
    private let explicitWorkRoot: URL?
    private let explicitResourcesDir: URL?
    private let allowMock: Bool
    private let logger = Logger(subsystem: "app.comic.enhance.dev", category: "DaemonClient")

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutReader: PipeLineStream?
    private var stderrReader: PipeLineStream?
    private var stdoutTask: Task<Void, Never>?
    private var stderrTask: Task<Void, Never>?

    private var nextRequestId: UInt64 = 1
    private var pending: [UInt64: CheckedContinuation<Data, Error>] = [:]
    private var intentionalStop = false
    private var restartCount = 0
    private var protocolMismatchError: DaemonClientError?
    private var negotiatedProtocolVersion: Int?

    private var eventContinuation: AsyncStream<DaemonEvent>.Continuation?
    public nonisolated let events: AsyncStream<DaemonEvent>

    public init(
        binaryURL: URL? = nil,
        workRoot: URL? = nil,
        resourcesDir: URL? = nil,
        allowMock: Bool = false
    ) {
        self.explicitBinaryURL = binaryURL
        self.explicitWorkRoot = workRoot
        self.explicitResourcesDir = resourcesDir
        self.allowMock = allowMock

        var continuation: AsyncStream<DaemonEvent>.Continuation?
        self.events = AsyncStream { cont in
            continuation = cont
        }
        self.eventContinuation = continuation
    }

    public func start() throws {
        intentionalStop = false
        if let process, process.isRunning {
            return
        }
        try launchProcess()
    }

    public func stop() async {
        intentionalStop = true
        protocolMismatchError = nil
        negotiatedProtocolVersion = nil
        let proc = process
        let stdin = stdinHandle
        process = nil
        stdinHandle = nil

        failAllPending(with: DaemonClientError.notRunning)

        if let stdin {
            try? stdin.close()
        }

        if let proc, proc.isRunning {
            // Give the daemon a brief moment to exit cleanly on stdin EOF.
            let deadline = Date().addingTimeInterval(0.25)
            while proc.isRunning && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            if proc.isRunning {
                proc.terminate()
            }
        }

        stdoutReader?.stop()
        stderrReader?.stop()
        stdoutReader = nil
        stderrReader = nil
        stdoutTask?.cancel()
        stderrTask?.cancel()
        protocolMismatchError = nil
        negotiatedProtocolVersion = nil
        stdoutTask = nil
        stderrTask = nil
    }

    public func currentPid() -> Int32? {
        guard let process, process.isRunning else { return nil }
        return process.processIdentifier
    }

    /// 读取 daemon 当前物理内存占用（`ri_phys_footprint`，与活动监视器"内存"列一致）。
    public func currentPhysicalFootprintBytes() -> UInt64? {
        guard let pid = currentPid() else { return nil }
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rusagePtr in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rusagePtr)
            }
        }
        guard rc == 0 else { return nil }
        return info.ri_phys_footprint
    }

    /// 当无在途 RPC 且物理内存超过阈值时，平滑重启 daemon 以归还 Core ML/Espresso 滞留的 DefaultMallocZone 页。
    @discardableResult
    public func recycleIfIdleAndBloated(thresholdBytes: UInt64 = 80 * 1024 * 1024) async -> Bool {
        guard pending.isEmpty,
              let bytes = currentPhysicalFootprintBytes(),
              bytes > thresholdBytes else {
            return false
        }
        logger.notice("Recycling bloated idle daemon (footprint=\(bytes) bytes, threshold=\(thresholdBytes))")
        await stop()
        do {
            try start()
            return true
        } catch {
            logger.error("Failed to restart daemon after idle recycle: \(error.localizedDescription)")
            return false
        }
    }

    public func getRestartCount() -> Int {
        restartCount
    }

    public func resolvedWorkRootPath() -> String {
        resolveWorkRootURL().path
    }

    public static func defaultWorkRootURL(bundleIdentifier: String?) -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let folderName = (bundleIdentifier == "app.comic.enhance")
            ? "app.comic.enhance"
            : "app.comic.enhance.dev"
        return appSupport
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent("work", isDirectory: true)
    }

    // MARK: - Typed RPC Methods

    public func ping() async throws -> PingResult {
        let result = try await call(method: "system.ping", params: EmptyParams(), as: PingResult.self)
        negotiatedProtocolVersion = result.protocolVersion
        if result.protocolVersion != DaemonProtocol.supportedVersion {
            protocolMismatchError = .protocolVersionMismatch(
                expected: DaemonProtocol.supportedVersion,
                actual: result.protocolVersion
            )
        } else {
            protocolMismatchError = nil
        }
        return result
    }

    public func verifyProtocolVersion(_ version: Int) throws {
        negotiatedProtocolVersion = version
        if version != DaemonProtocol.supportedVersion {
            let err = DaemonClientError.protocolVersionMismatch(
                expected: DaemonProtocol.supportedVersion,
                actual: version
            )
            protocolMismatchError = err
            throw err
        }
        protocolMismatchError = nil
    }

    public func listLibrary() async throws -> LibraryIndex {
        try await call(method: "library.list", params: EmptyParams(), as: LibraryIndex.self)
    }

    public func addLibraryPath(_ path: String) async throws -> LibraryEntry {
        try await call(method: "library.add_path", params: AddPathParams(path: path), as: LibraryEntry.self)
    }

    public func removeLibraryEntry(id: String) async throws {
        _ = try await call(method: "library.remove_entry", params: RemoveEntryParams(id: id), as: OkResult.self)
    }

    public func previewLibraryScan(root: String) async throws -> LibraryScanPreview {
        try await call(method: "library.preview_scan", params: PreviewScanParams(root: root), as: LibraryScanPreview.self)
    }

    public func importLibraryPaths(_ paths: [String]) async throws -> LibraryScanResult {
        try await call(method: "library.import_paths", params: ImportPathsParams(paths: paths), as: LibraryScanResult.self)
    }

    public func touchLibrary(path: String, page: UInt32? = nil) async throws {
        _ = try await call(method: "library.touch", params: TouchLibraryParams(path: path, page: page), as: OkResult.self)
    }

    public func createLibraryCollection(title: String, entryIds: [String]) async throws -> LibraryCollection {
        try await call(
            method: "library.collection.create",
            params: CreateCollectionParams(title: title, entryIds: entryIds),
            as: LibraryCollection.self
        )
    }

    public func addLibraryCollectionEntries(id: String, entryIds: [String]) async throws {
        _ = try await call(
            method: "library.collection.add_entries",
            params: CollectionAddEntriesParams(id: id, entryIds: entryIds),
            as: OkResult.self
        )
    }

    public func removeLibraryCollectionEntry(id: String, entryId: String) async throws {
        _ = try await call(
            method: "library.collection.remove_entry",
            params: CollectionRemoveEntryParams(id: id, entryId: entryId),
            as: OkResult.self
        )
    }

    public func moveLibraryCollectionEntry(id: String, entryId: String, delta: Int32) async throws {
        _ = try await call(
            method: "library.collection.move_entry",
            params: CollectionMoveEntryParams(id: id, entryId: entryId, delta: delta),
            as: OkResult.self
        )
    }

    public func renameLibraryCollection(id: String, title: String) async throws {
        _ = try await call(
            method: "library.collection.rename",
            params: CollectionRenameParams(id: id, title: title),
            as: OkResult.self
        )
    }

    public func dissolveLibraryCollection(id: String) async throws {
        _ = try await call(
            method: "library.collection.dissolve",
            params: CollectionDissolveParams(id: id),
            as: OkResult.self
        )
    }

    public func validateExternalOpenPath(_ path: String) async throws -> String {
        let res = try await call(
            method: "system.validate_external_open_path",
            params: ValidateExternalOpenPathParams(path: path),
            as: ValidatedPathResult.self
        )
        return res.path
    }

    public func listEngines() async throws -> [EngineInfo] {
        try await call(method: "engine.list", params: EmptyParams(), as: [EngineInfo].self)
    }

    public func getReaderState(source: String? = nil, jobId: String? = nil) async throws -> ReaderState {
        try await call(
            method: "reader.state",
            params: ReaderStateParams(jobId: jobId, source: source),
            as: ReaderState.self
        )
    }

    public func prepareReaderPages(
        source: String? = nil,
        jobId: String? = nil,
        pageIndexes: [UInt32],
        preferOriginal: Bool = false
    ) async throws -> [ReaderPageFile] {
        try await call(
            method: "reader.prepare_pages",
            params: PreparePagesParams(
                jobId: jobId,
                source: source,
                pageIndexes: pageIndexes,
                preferOriginal: preferOriginal
            ),
            as: [ReaderPageFile].self
        )
    }

    public func enhanceReaderPages(
        source: String? = nil,
        jobId: String? = nil,
        pageIndexes: [UInt32],
        options: EnhanceOptionsDto? = nil
    ) async throws -> [ReaderPageFile] {
        try await call(
            method: "reader.enhance_pages",
            params: EnhancePagesParams(
                source: source,
                jobId: jobId,
                pageIndexes: pageIndexes,
                options: options
            ),
            as: [ReaderPageFile].self
        )
    }

    public func cancelReaderEnhance() async throws {
        _ = try await call(method: "reader.cancel_enhance", params: EmptyParams(), as: OkResult.self)
    }

    public func preheatReaderEngine(options: EnhanceOptionsDto? = nil) async throws {
        _ = try await call(
            method: "reader.preheat_engine",
            params: PreheatParams(options: options),
            as: OkResult.self
        )
    }

    public func unloadReaderModels() async throws {
        _ = try await call(method: "reader.unload_models", params: EmptyParams(), as: OkResult.self)
    }

    public func lookupReaderEnhancePages(
        source: String? = nil,
        jobId: String? = nil,
        pageIndexes: [UInt32],
        options: EnhanceOptionsDto? = nil
    ) async throws -> [ReaderPageFile] {
        try await call(
            method: "reader.lookup_enhance_pages",
            params: EnhancePagesParams(
                source: source,
                jobId: jobId,
                pageIndexes: pageIndexes,
                options: options
            ),
            as: [ReaderPageFile].self
        )
    }

    public func readerEnhanceCacheStats() async throws -> EnhanceCacheStats {
        try await call(method: "reader.enhance_cache_stats", params: EmptyParams(), as: EnhanceCacheStats.self)
    }

    public func clearReaderEnhanceCache() async throws -> EnhanceCacheClearResult {
        try await call(method: "reader.clear_enhance_cache", params: EmptyParams(), as: EnhanceCacheClearResult.self)
    }

    // MARK: - Whole-Book Jobs, Preview, Cache & Diagnostics

    public func createJob(_ req: CreateJobRequest) async throws -> CreateJobResult {
        try await call(method: "job.create", params: req, as: CreateJobResult.self)
    }

    public func retryJob(jobId: String) async throws -> CreateJobResult {
        try await call(method: "job.retry", params: JobIdParams(jobId: jobId), as: CreateJobResult.self)
    }

    public func probeResume(path: String) async throws -> ResumeHint? {
        try await call(method: "job.probe_resume", params: PathParams(path: path), as: ResumeHint?.self)
    }

    public func cancelJob(jobId: String) async throws {
        _ = try await call(method: "job.cancel", params: JobIdParams(jobId: jobId), as: OkResult.self)
    }

    public func getJob(jobId: String) async throws -> JobStatus {
        try await call(method: "job.get", params: JobIdParams(jobId: jobId), as: JobStatus.self)
    }

    public func listJobs() async throws -> [JobStatus] {
        try await call(method: "job.list", params: EmptyParams(), as: [JobStatus].self)
    }

    public func clearFinishedJobs() async throws -> ClearFinishedJobsResult {
        try await call(method: "job.clear_finished", params: EmptyParams(), as: ClearFinishedJobsResult.self)
    }

    public func removeJob(jobId: String) async throws {
        _ = try await call(method: "job.remove", params: JobIdParams(jobId: jobId), as: OkResult.self)
    }

    public func validateSource(path: String) async throws -> ValidateResult {
        try await call(method: "engine.validate_source", params: PathParams(path: path), as: ValidateResult.self)
    }

    public func estimateDiskUsage(
        path: String,
        scale: UInt8,
        engine: String?,
        imageFormat: String?,
        outputDir: String?,
        jpegQuality: UInt8?,
        outputMaxSide: UInt32?
    ) async throws -> DiskEstimate {
        try await call(
            method: "engine.estimate_disk_usage",
            params: EstimateDiskUsageParams(
                path: path,
                scale: scale,
                engine: engine,
                imageFormat: imageFormat,
                outputDir: outputDir,
                jpegQuality: jpegQuality,
                outputMaxSide: outputMaxSide
            ),
            as: DiskEstimate.self
        )
    }

    public func listGpus() async throws -> [GpuInfo] {
        try await call(method: "engine.list_gpus", params: EmptyParams(), as: [GpuInfo].self)
    }

    public func getEngineStatus() async throws -> EngineStatus {
        try await call(method: "engine.status", params: EmptyParams(), as: EngineStatus.self)
    }

    public func previewPage(
        source: String,
        pageIndex: UInt32,
        options: EnhanceOptionsDto? = nil
    ) async throws -> PreviewResult {
        try await call(
            method: "engine.preview_page",
            params: PreviewPageParams(source: source, pageIndex: pageIndex, options: options),
            as: PreviewResult.self
        )
    }

    public func cacheOverview() async throws -> CacheOverview {
        try await call(method: "cache.overview", params: EmptyParams(), as: CacheOverview.self)
    }

    public func clearCacheGroup(id: CacheGroupId) async throws -> CacheClearResult {
        try await call(method: "cache.clear_group", params: CacheGroupParams(id: id), as: CacheClearResult.self)
    }

    public func cacheGroupEntries(id: CacheGroupId) async throws -> [CacheEntry] {
        try await call(method: "cache.group_entries", params: CacheGroupParams(id: id), as: [CacheEntry].self)
    }

    public func clearCacheEntry(id: CacheGroupId, key: String) async throws -> CacheClearResult {
        try await call(method: "cache.clear_entry", params: CacheEntryParams(id: id, key: key), as: CacheClearResult.self)
    }

    public func cacheBookEntries() async throws -> [BookCacheEntry] {
        try await call(method: "cache.book_entries", params: EmptyParams(), as: [BookCacheEntry].self)
    }

    public func clearBookCache(parts: [CachePartRef]) async throws -> CacheClearResult {
        try await call(method: "cache.clear_book", params: CacheBookPartsParams(parts: parts), as: CacheClearResult.self)
    }

    public func doctor() async throws -> DoctorReport {
        try await call(method: "system.doctor", params: EmptyParams(), as: DoctorReport.self)
    }

    public func exportDiagnostics() async throws -> DiagnosticsExportResult {
        try await call(method: "system.export_diagnostics", params: EmptyParams(), as: DiagnosticsExportResult.self)
    }

    // MARK: - Core RPC Transport

    private func call<Params: Encodable, ResultType: Decodable>(
        method: String,
        params: Params,
        as type: ResultType.Type
    ) async throws -> ResultType {
        if method != "system.ping", let mismatch = protocolMismatchError {
            throw mismatch
        }
        if process == nil || process?.isRunning == false {
            if !intentionalStop {
                try launchProcess()
            } else {
                throw DaemonClientError.notRunning
            }
        }

        guard let stdinHandle else {
            throw DaemonClientError.notRunning
        }

        let id = nextRequestId
        nextRequestId &+= 1

        let envelope = RpcRequestEnvelope(id: id, method: method, params: params)
        var payload = try JSONEncoder().encode(envelope)
        payload.append(0x0A) // '\n'

        let responseData: Data = try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            do {
                try stdinHandle.write(contentsOf: payload)
            } catch {
                pending.removeValue(forKey: id)
                continuation.resume(throwing: error)
            }
        }

        let decoded = try JSONDecoder().decode(RawResponseEnvelope<ResultType>.self, from: responseData)
        if let err = decoded.error {
            throw DaemonClientError.rpc(err)
        }
        guard let result = decoded.result else {
            throw DaemonClientError.invalidResponse("响应既无 result 也无 error (id=\(id))")
        }
        return result
    }

    // MARK: - Process Lifecycle

    private func resolveBinaryURL() throws -> URL {
        if let explicitBinaryURL {
            if FileManager.default.isExecutableFile(atPath: explicitBinaryURL.path) {
                return explicitBinaryURL
            }
            throw DaemonClientError.binaryNotFound(explicitBinaryURL.path)
        }

        if let envPath = ProcessInfo.processInfo.environment["PURECOMIC_DAEMON_BIN"], !envPath.isEmpty {
            let url = URL(fileURLWithPath: envPath)
            if FileManager.default.isExecutableFile(atPath: url.path) {
                return url
            }
        }

        if let exeDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            let sibling = exeDir.appendingPathComponent("purecomic-daemon")
            if FileManager.default.isExecutableFile(atPath: sibling.path) {
                return sibling
            }
        }

        throw DaemonClientError.binaryNotFound("未找到 sibling purecomic-daemon 或 PURECOMIC_DAEMON_BIN")
    }

    private func resolveWorkRootURL() -> URL {
        if let explicitWorkRoot {
            return explicitWorkRoot
        }
        if let envPath = ProcessInfo.processInfo.environment["PURECOMIC_WORK_ROOT"], !envPath.isEmpty {
            return URL(fileURLWithPath: envPath)
        }
        return Self.defaultWorkRootURL(bundleIdentifier: Bundle.main.bundleIdentifier)
    }

    private func resolveResourcesDirURL() -> URL? {
        if let explicitResourcesDir {
            return explicitResourcesDir
        }
        if let envPath = ProcessInfo.processInfo.environment["PURECOMIC_RESOURCES_DIR"], !envPath.isEmpty {
            return URL(fileURLWithPath: envPath)
        }
        if let resDir = Bundle.main.resourceURL?.appendingPathComponent("third_party", isDirectory: true),
           FileManager.default.fileExists(atPath: resDir.path) {
            return resDir
        }
        return nil
    }

    private func launchProcess() throws {
        stdoutReader?.stop()
        stderrReader?.stop()
        stdoutReader = nil
        stderrReader = nil
        stdoutTask?.cancel()
        stderrTask?.cancel()
        protocolMismatchError = nil
        negotiatedProtocolVersion = nil

        let binaryURL = try resolveBinaryURL()
        let workRootURL = resolveWorkRootURL()
        try FileManager.default.createDirectory(at: workRootURL, withIntermediateDirectories: true)

        var arguments = ["--work-root", workRootURL.path]
        if let resURL = resolveResourcesDirURL() {
            arguments.append(contentsOf: ["--resources-dir", resURL.path])
        }
        if allowMock {
            arguments.append("--allow-mock")
        }

        let proc = Process()
        proc.executableURL = binaryURL
        proc.arguments = arguments

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()

        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let stdoutStream = PipeLineStream(handle: stdoutPipe.fileHandleForReading)
        let stderrStream = PipeLineStream(handle: stderrPipe.fileHandleForReading)

        proc.terminationHandler = { [weak self] terminated in
            let pid = terminated.processIdentifier
            let status = terminated.terminationStatus
            Task {
                await self?.handleProcessExit(pid: pid, status: status)
            }
        }

        try proc.run()
        let launchedPid = proc.processIdentifier
        self.process = proc
        self.stdinHandle = stdinPipe.fileHandleForWriting
        self.stdoutReader = stdoutStream
        self.stderrReader = stderrStream

        self.stdoutTask = Task.detached(priority: .userInitiated) { [weak self] in
            for await line in stdoutStream.lines {
                if Task.isCancelled { break }
                await self?.handleStdoutLine(line)
            }
        }

        let log = self.logger
        self.stderrTask = Task.detached(priority: .utility) {
            for await line in stderrStream.lines {
                if Task.isCancelled { break }
                log.debug("[daemon] \(line, privacy: .public)")
            }
        }

        logger.info("Started purecomic-daemon pid=\(launchedPid)")
    }

    private func handleStdoutLine(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return }

        guard let header = try? JSONDecoder().decode(RawFrameHeader.self, from: data) else {
            logger.warning("Ignoring unparseable daemon line: \(trimmed, privacy: .public)")
            return
        }

        if let id = header.id {
            if let cont = pending.removeValue(forKey: id) {
                cont.resume(returning: data)
            }
            return
        }

        if let eventName = header.event {
            switch eventName {
            case "daemon.ready":
                if let env = try? JSONDecoder().decode(RawEventEnvelope<DaemonReadyPayload>.self, from: data) {
                    negotiatedProtocolVersion = env.payload.protocolVersion
                    if env.payload.protocolVersion != DaemonProtocol.supportedVersion {
                        protocolMismatchError = .protocolVersionMismatch(
                            expected: DaemonProtocol.supportedVersion,
                            actual: env.payload.protocolVersion
                        )
                    } else {
                        protocolMismatchError = nil
                    }
                    eventContinuation?.yield(.ready(env.payload))
                }
            case "job.progress":
                if let env = try? JSONDecoder().decode(RawEventEnvelope<JobProgressEvent>.self, from: data) {
                    eventContinuation?.yield(.progress(env.payload))
                }
            default:
                logger.debug("Unhandled daemon event: \(eventName, privacy: .public)")
            }
        }
    }

    private func handleProcessExit(pid: Int32, status: Int32) async {
        guard process?.processIdentifier == pid else { return }
        process = nil
        stdinHandle = nil
        stdoutReader?.stop()
        stderrReader?.stop()
        stdoutReader = nil
        stderrReader = nil
        stdoutTask?.cancel()
        stderrTask?.cancel()
        protocolMismatchError = nil
        negotiatedProtocolVersion = nil
        stdoutTask = nil
        stderrTask = nil

        failAllPending(with: DaemonClientError.processExited(status))

        if intentionalStop {
            return
        }

        restartCount += 1
        logger.error("purecomic-daemon (pid=\(pid)) exited unexpectedly with status \(status); restarting (#\(self.restartCount))")
        eventContinuation?.yield(.crashed(status: status))

        try? await Task.sleep(for: .milliseconds(250))
        guard !intentionalStop, process == nil else { return }

        do {
            try launchProcess()
            if let newPid = process?.processIdentifier {
                eventContinuation?.yield(.restarted(pid: newPid))
            }
        } catch {
            logger.error("Failed to restart purecomic-daemon: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func failAllPending(with error: Error) {
        let inflight = pending
        pending.removeAll()
        for (_, cont) in inflight {
            cont.resume(throwing: error)
        }
    }
}
