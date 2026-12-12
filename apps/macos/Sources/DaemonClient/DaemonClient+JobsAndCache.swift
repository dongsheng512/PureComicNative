import Foundation

extension DaemonClient {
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

}
