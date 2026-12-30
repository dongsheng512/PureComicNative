@testable import DaemonClient
import Foundation
import Testing

private struct MethodFixtureMeta: Decodable {
    let method: String
}

private struct ErrorFixturesFile: Decodable {
    let errors: [RawResponseEnvelope<OkResult>]
}

private struct EventFixturesFile: Decodable {
    let ready: RawEventEnvelope<DaemonReadyPayload>
    let progress: RawEventEnvelope<JobProgressEvent>
}

@Suite("Protocol Contract Tests")
struct ProtocolContractTests {
    private static func fixturesDir() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // DaemonClientTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // macos
            .deletingLastPathComponent() // apps
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("protocol/fixtures", isDirectory: true)
    }

    private static func loadMethodFixture(_ method: String) throws -> (request: Data, response: Data) {
        let url = fixturesDir().appendingPathComponent("\(method).json")
        let data = try Data(contentsOf: url)
        let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let reqObj = try #require(obj["request"])
        let respObj = try #require(obj["response"])
        let reqData = try JSONSerialization.data(withJSONObject: reqObj, options: [.sortedKeys])
        let respData = try JSONSerialization.data(withJSONObject: respObj, options: [.sortedKeys])
        return (reqData, respData)
    }

    private static func stripNulls(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict where !(v is NSNull) {
                out[k] = stripNulls(v)
            }
            return out
        }
        if let arr = value as? [Any] {
            return arr.map { stripNulls($0) }
        }
        return value
    }

    private static func assertJsonEqual(_ actualData: Data, _ expectedData: Data, _ context: String) throws {
        let actualObj = stripNulls(try JSONSerialization.jsonObject(with: actualData))
        let expectedObj = stripNulls(try JSONSerialization.jsonObject(with: expectedData))
        let actualNorm = try JSONSerialization.data(withJSONObject: actualObj, options: [.sortedKeys])
        let expectedNorm = try JSONSerialization.data(withJSONObject: expectedObj, options: [.sortedKeys])
        let actualStr = String(decoding: actualNorm, as: UTF8.self)
        let expectedStr = String(decoding: expectedNorm, as: UTF8.self)
        #expect(actualStr == expectedStr, "\(context) JSON mismatch")
    }

    @Test("All 49 RPC fixtures decode and encode cleanly")
    func all49MethodsContract() throws {
        let dir = Self.fixturesDir()
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        let methodFiles = files.filter {
            $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix("_")
        }

        let decoder = JSONDecoder()
        let encoder = JSONEncoder()

        let contracts: [String: (Data, Data) throws -> Void] = [
            "system.ping": { req, resp in
                try Self.assertJsonEqual(encoder.encode(EmptyParams()), req, "system.ping.req")
                _ = try decoder.decode(PingResult.self, from: resp)
            },
            "system.validate_external_open_path": { req, resp in
                try Self.assertJsonEqual(
                    encoder.encode(ValidateExternalOpenPathParams(path: "/tmp/sample.cbz")),
                    req,
                    "system.validate_external_open_path.req"
                )
                _ = try decoder.decode(ValidatedPathResult.self, from: resp)
            },
            "system.doctor": { req, resp in
                try Self.assertJsonEqual(encoder.encode(EmptyParams()), req, "system.doctor.req")
                _ = try decoder.decode(DoctorReport.self, from: resp)
            },
            "system.export_diagnostics": { req, resp in
                try Self.assertJsonEqual(encoder.encode(EmptyParams()), req, "system.export_diagnostics.req")
                _ = try decoder.decode(DiagnosticsExportResult.self, from: resp)
            },
            "library.list": { req, resp in
                try Self.assertJsonEqual(encoder.encode(EmptyParams()), req, "library.list.req")
                _ = try decoder.decode(LibraryIndex.self, from: resp)
            },
            "library.add_path": { req, resp in
                try Self.assertJsonEqual(encoder.encode(AddPathParams(path: "/tmp/sample.cbz")), req, "library.add_path.req")
                _ = try decoder.decode(LibraryEntry.self, from: resp)
            },
            "library.remove_entry": { req, resp in
                try Self.assertJsonEqual(encoder.encode(RemoveEntryParams(id: "book-001")), req, "library.remove_entry.req")
                _ = try decoder.decode(OkResult.self, from: resp)
            },
            "library.preview_scan": { req, resp in
                try Self.assertJsonEqual(encoder.encode(PreviewScanParams(root: "/tmp/comics")), req, "library.preview_scan.req")
                _ = try decoder.decode(LibraryScanPreview.self, from: resp)
            },
            "library.import_paths": { req, resp in
                try Self.assertJsonEqual(encoder.encode(ImportPathsParams(paths: ["/tmp/comics/vol1.cbz"])), req, "library.import_paths.req")
                _ = try decoder.decode(LibraryScanResult.self, from: resp)
            },
            "library.touch": { req, resp in
                try Self.assertJsonEqual(encoder.encode(TouchLibraryParams(path: "/tmp/sample.cbz", page: 3)), req, "library.touch.req")
                _ = try decoder.decode(OkResult.self, from: resp)
            },
            "library.set_meta": { req, resp in
                try Self.assertJsonEqual(
                    encoder.encode(SetEntryMetaParams(id: "book-001", starred: true, tags: ["favorites", "sci-fi"])),
                    req,
                    "library.set_meta.req"
                )
                _ = try decoder.decode(OkResult.self, from: resp)
            },
            "library.add_read_time": { req, resp in
                try Self.assertJsonEqual(
                    encoder.encode(AddReadTimeParams(path: "/tmp/sample.cbz", seconds: 120)),
                    req,
                    "library.add_read_time.req"
                )
                _ = try decoder.decode(OkResult.self, from: resp)
            },
            "library.collection.create": { req, resp in
                try Self.assertJsonEqual(encoder.encode(CreateCollectionParams(title: "Sample Series", entryIds: ["book-001"])), req, "library.collection.create.req")
                _ = try decoder.decode(LibraryCollection.self, from: resp)
            },
            "library.collection.add_entries": { req, resp in
                try Self.assertJsonEqual(encoder.encode(CollectionAddEntriesParams(id: "col-001", entryIds: ["book-002"])), req, "library.collection.add_entries.req")
                _ = try decoder.decode(OkResult.self, from: resp)
            },
            "library.collection.remove_entry": { req, resp in
                try Self.assertJsonEqual(encoder.encode(CollectionRemoveEntryParams(id: "col-001", entryId: "book-002")), req, "library.collection.remove_entry.req")
                _ = try decoder.decode(OkResult.self, from: resp)
            },
            "library.collection.move_entry": { req, resp in
                try Self.assertJsonEqual(encoder.encode(CollectionMoveEntryParams(id: "col-001", entryId: "book-001", delta: 1)), req, "library.collection.move_entry.req")
                _ = try decoder.decode(OkResult.self, from: resp)
            },
            "library.collection.rename": { req, resp in
                try Self.assertJsonEqual(encoder.encode(CollectionRenameParams(id: "col-001", title: "Renamed Series")), req, "library.collection.rename.req")
                _ = try decoder.decode(OkResult.self, from: resp)
            },
            "library.collection.dissolve": { req, resp in
                try Self.assertJsonEqual(encoder.encode(CollectionDissolveParams(id: "col-001")), req, "library.collection.dissolve.req")
                _ = try decoder.decode(OkResult.self, from: resp)
            },
            "library.collection.set_cover": { req, resp in
                try Self.assertJsonEqual(encoder.encode(CollectionSetCoverParams(id: "col-001", entryId: "book-001")), req, "library.collection.set_cover.req")
                _ = try decoder.decode(OkResult.self, from: resp)
            },
            "library.collection.set_order": { req, resp in
                try Self.assertJsonEqual(encoder.encode(CollectionSetOrderParams(id: "col-001", entryIds: ["book-002", "book-001"])), req, "library.collection.set_order.req")
                _ = try decoder.decode(OkResult.self, from: resp)
            },
            "job.create": { req, resp in
                let dto = CreateJobRequest(
                    source: "/tmp/sample.cbz",
                    engine: "realcugan-coreml",
                    preset: "balanced",
                    output: OutputOptionsDto(dir: "/tmp/out", container: "cbz", imageFormat: "jpeg", jpegQuality: 92, webpQuality: nil, naming: nil, outputMaxSide: 3200),
                    enhance: EnhanceDto(scale: 2, noiseLevel: 0, tileSize: nil, tta: false, gpuId: nil, cuganModel: "up2x-conservative")
                )
                try Self.assertJsonEqual(encoder.encode(dto), req, "job.create.req")
                _ = try decoder.decode(CreateJobResult.self, from: resp)
            },
            "job.retry": { req, resp in
                try Self.assertJsonEqual(encoder.encode(JobIdParams(jobId: "job-001")), req, "job.retry.req")
                _ = try decoder.decode(CreateJobResult.self, from: resp)
            },
            "job.probe_resume": { req, resp in
                try Self.assertJsonEqual(encoder.encode(PathParams(path: "/tmp/sample.cbz")), req, "job.probe_resume.req")
                _ = try decoder.decode(ResumeHint?.self, from: resp)
            },
            "job.cancel": { req, resp in
                try Self.assertJsonEqual(encoder.encode(JobIdParams(jobId: "job-001")), req, "job.cancel.req")
                _ = try decoder.decode(OkResult.self, from: resp)
            },
            "job.get": { req, resp in
                try Self.assertJsonEqual(encoder.encode(JobIdParams(jobId: "job-001")), req, "job.get.req")
                _ = try decoder.decode(JobStatus.self, from: resp)
            },
            "job.list": { req, resp in
                try Self.assertJsonEqual(encoder.encode(EmptyParams()), req, "job.list.req")
                _ = try decoder.decode([JobStatus].self, from: resp)
            },
            "job.clear_finished": { req, resp in
                try Self.assertJsonEqual(encoder.encode(EmptyParams()), req, "job.clear_finished.req")
                _ = try decoder.decode(ClearFinishedJobsResult.self, from: resp)
            },
            "job.remove": { req, resp in
                try Self.assertJsonEqual(encoder.encode(JobIdParams(jobId: "job-001")), req, "job.remove.req")
                _ = try decoder.decode(OkResult.self, from: resp)
            },
            "engine.validate_source": { req, resp in
                try Self.assertJsonEqual(encoder.encode(PathParams(path: "/tmp/sample.cbz")), req, "engine.validate_source.req")
                _ = try decoder.decode(ValidateResult.self, from: resp)
            },
            "engine.estimate_disk_usage": { req, resp in
                let p = EstimateDiskUsageParams(path: "/tmp/sample.cbz", scale: 2, engine: "realcugan-coreml", imageFormat: "jpeg", outputDir: "/tmp/out", jpegQuality: 92, outputMaxSide: 3200)
                try Self.assertJsonEqual(encoder.encode(p), req, "engine.estimate_disk_usage.req")
                _ = try decoder.decode(DiskEstimate.self, from: resp)
            },
            "engine.list_gpus": { req, resp in
                try Self.assertJsonEqual(encoder.encode(EmptyParams()), req, "engine.list_gpus.req")
                _ = try decoder.decode([GpuInfo].self, from: resp)
            },
            "engine.status": { req, resp in
                try Self.assertJsonEqual(encoder.encode(EmptyParams()), req, "engine.status.req")
                _ = try decoder.decode(EngineStatus.self, from: resp)
            },
            "engine.preview_page": { req, resp in
                let opts = EnhanceOptionsDto(preset: "balanced", scale: 2, noiseLevel: 0, tta: false, gpuId: nil, engine: "realcugan-coreml", cuganModel: "up2x-conservative")
                try Self.assertJsonEqual(encoder.encode(PreviewPageParams(source: "/tmp/sample.cbz", pageIndex: 0, options: opts)), req, "engine.preview_page.req")
                _ = try decoder.decode(PreviewResult.self, from: resp)
            },
            "engine.list": { req, resp in
                try Self.assertJsonEqual(encoder.encode(EmptyParams()), req, "engine.list.req")
                _ = try decoder.decode([EngineInfo].self, from: resp)
            },
            "cache.overview": { req, resp in
                try Self.assertJsonEqual(encoder.encode(EmptyParams()), req, "cache.overview.req")
                _ = try decoder.decode(CacheOverview.self, from: resp)
            },
            "cache.clear_group": { req, resp in
                try Self.assertJsonEqual(encoder.encode(CacheGroupParams(id: .reader)), req, "cache.clear_group.req")
                _ = try decoder.decode(CacheClearResult.self, from: resp)
            },
            "cache.group_entries": { req, resp in
                try Self.assertJsonEqual(encoder.encode(CacheGroupParams(id: .reader)), req, "cache.group_entries.req")
                _ = try decoder.decode([CacheEntry].self, from: resp)
            },
            "cache.clear_entry": { req, resp in
                try Self.assertJsonEqual(encoder.encode(CacheEntryParams(id: .reader, key: "book-001")), req, "cache.clear_entry.req")
                _ = try decoder.decode(CacheClearResult.self, from: resp)
            },
            "cache.book_entries": { req, resp in
                try Self.assertJsonEqual(encoder.encode(EmptyParams()), req, "cache.book_entries.req")
                _ = try decoder.decode([BookCacheEntry].self, from: resp)
            },
            "cache.clear_book": { req, resp in
                try Self.assertJsonEqual(encoder.encode(CacheBookPartsParams(parts: [CachePartRef(group: .reader, key: "book-001")])), req, "cache.clear_book.req")
                _ = try decoder.decode(CacheClearResult.self, from: resp)
            },
            "reader.state": { req, resp in
                try Self.assertJsonEqual(encoder.encode(ReaderStateParams(jobId: nil, source: "/tmp/sample.cbz")), req, "reader.state.req")
                _ = try decoder.decode(ReaderState.self, from: resp)
            },
            "reader.prepare_pages": { req, resp in
                try Self.assertJsonEqual(encoder.encode(PreparePagesParams(jobId: nil, source: "/tmp/sample.cbz", pageIndexes: [0, 1], preferOriginal: true)), req, "reader.prepare_pages.req")
                _ = try decoder.decode([ReaderPageFile].self, from: resp)
            },
            "reader.enhance_pages": { req, resp in
                let opts = EnhanceOptionsDto(preset: "balanced", scale: 2, noiseLevel: 0, tta: false, gpuId: nil, engine: "realcugan-coreml", cuganModel: "up2x-conservative")
                try Self.assertJsonEqual(encoder.encode(EnhancePagesParams(source: "/tmp/sample.cbz", jobId: nil, pageIndexes: [0], options: opts)), req, "reader.enhance_pages.req")
                _ = try decoder.decode([ReaderPageFile].self, from: resp)
            },
            "reader.lookup_enhance_pages": { req, resp in
                let opts = EnhanceOptionsDto(preset: "balanced", scale: 2, noiseLevel: 0, tta: false, gpuId: nil, engine: "realcugan-coreml", cuganModel: "up2x-conservative")
                try Self.assertJsonEqual(encoder.encode(EnhancePagesParams(source: "/tmp/sample.cbz", jobId: nil, pageIndexes: [0], options: opts)), req, "reader.lookup_enhance_pages.req")
                _ = try decoder.decode([ReaderPageFile].self, from: resp)
            },
            "reader.enhance_cache_stats": { req, resp in
                try Self.assertJsonEqual(encoder.encode(EmptyParams()), req, "reader.enhance_cache_stats.req")
                _ = try decoder.decode(EnhanceCacheStats.self, from: resp)
            },
            "reader.clear_enhance_cache": { req, resp in
                try Self.assertJsonEqual(encoder.encode(EmptyParams()), req, "reader.clear_enhance_cache.req")
                _ = try decoder.decode(EnhanceCacheClearResult.self, from: resp)
            },
            "reader.cancel_enhance": { req, resp in
                try Self.assertJsonEqual(encoder.encode(EmptyParams()), req, "reader.cancel_enhance.req")
                _ = try decoder.decode(OkResult.self, from: resp)
            },
            "reader.preheat_engine": { req, resp in
                let opts = EnhanceOptionsDto(preset: "balanced", scale: 2, noiseLevel: 0, tta: false, gpuId: nil, engine: "realcugan-coreml", cuganModel: "up2x-conservative")
                try Self.assertJsonEqual(encoder.encode(PreheatParams(options: opts)), req, "reader.preheat_engine.req")
                _ = try decoder.decode(OkResult.self, from: resp)
            },
            "reader.unload_models": { req, resp in
                try Self.assertJsonEqual(encoder.encode(EmptyParams()), req, "reader.unload_models.req")
                _ = try decoder.decode(OkResult.self, from: resp)
            },
        ]

        let diskMethods = Set(try methodFiles.map { url -> String in
            let meta = try decoder.decode(MethodFixtureMeta.self, from: Data(contentsOf: url))
            return meta.method
        })
        #expect(contracts.count == 49)
        #expect(diskMethods == Set(contracts.keys))

        for (method, check) in contracts {
            let (req, resp) = try Self.loadMethodFixture(method)
            try check(req, resp)
        }
    }

    @Test("Error and event fixtures decode into Swift wire envelopes")
    func errorAndEventFixtures() throws {
        let dir = Self.fixturesDir()
        let decoder = JSONDecoder()

        let errData = try Data(contentsOf: dir.appendingPathComponent("_error.json"))
        let errFile = try decoder.decode(ErrorFixturesFile.self, from: errData)
        #expect(errFile.errors.count == 2)
        #expect(errFile.errors[0].error?.code == "INVALID_ARGUMENT")
        #expect(errFile.errors[1].error?.detail == "permission denied")

        let evData = try Data(contentsOf: dir.appendingPathComponent("_events.json"))
        let evFile = try decoder.decode(EventFixturesFile.self, from: evData)
        #expect(evFile.ready.event == "daemon.ready")
        #expect(evFile.ready.payload.protocolVersion == DaemonProtocol.supportedVersion)
        #expect(evFile.progress.event == "job.progress")
        #expect(evFile.progress.payload.etaSec == 42)
    }
}
