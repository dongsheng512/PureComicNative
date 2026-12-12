import Foundation

public protocol ReaderDaemonServing: Sendable {
    func listEngines() async throws -> [EngineInfo]
    func touchLibrary(path: String, page: UInt32?) async throws
    func getReaderState(source: String?, jobId: String?) async throws -> ReaderState
    func prepareReaderPages(
        source: String?,
        jobId: String?,
        pageIndexes: [UInt32],
        preferOriginal: Bool
    ) async throws -> [ReaderPageFile]
    func enhanceReaderPages(
        source: String?,
        jobId: String?,
        pageIndexes: [UInt32],
        options: EnhanceOptionsDto?
    ) async throws -> [ReaderPageFile]
    func lookupReaderEnhancePages(
        source: String?,
        jobId: String?,
        pageIndexes: [UInt32],
        options: EnhanceOptionsDto?
    ) async throws -> [ReaderPageFile]
    func cancelReaderEnhance() async throws
    func preheatReaderEngine(options: EnhanceOptionsDto?) async throws
    func unloadReaderModels() async throws
    func readerEnhanceCacheStats() async throws -> EnhanceCacheStats
    func clearReaderEnhanceCache() async throws -> EnhanceCacheClearResult
}

public extension ReaderDaemonServing {
    func touchLibrary(path: String, page: UInt32? = nil) async throws {
        try await touchLibrary(path: path, page: page)
    }

    func getReaderState(source: String? = nil, jobId: String? = nil) async throws -> ReaderState {
        try await getReaderState(source: source, jobId: jobId)
    }

    func prepareReaderPages(
        source: String? = nil,
        jobId: String? = nil,
        pageIndexes: [UInt32],
        preferOriginal: Bool = false
    ) async throws -> [ReaderPageFile] {
        try await prepareReaderPages(
            source: source,
            jobId: jobId,
            pageIndexes: pageIndexes,
            preferOriginal: preferOriginal
        )
    }

    func enhanceReaderPages(
        source: String? = nil,
        jobId: String? = nil,
        pageIndexes: [UInt32],
        options: EnhanceOptionsDto? = nil
    ) async throws -> [ReaderPageFile] {
        try await enhanceReaderPages(
            source: source,
            jobId: jobId,
            pageIndexes: pageIndexes,
            options: options
        )
    }

    func lookupReaderEnhancePages(
        source: String? = nil,
        jobId: String? = nil,
        pageIndexes: [UInt32],
        options: EnhanceOptionsDto? = nil
    ) async throws -> [ReaderPageFile] {
        try await lookupReaderEnhancePages(
            source: source,
            jobId: jobId,
            pageIndexes: pageIndexes,
            options: options
        )
    }

    func preheatReaderEngine(options: EnhanceOptionsDto? = nil) async throws {
        try await preheatReaderEngine(options: options)
    }
}

extension DaemonClient: ReaderDaemonServing {}
