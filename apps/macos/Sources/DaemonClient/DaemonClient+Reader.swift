import Foundation

extension DaemonClient {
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

}
