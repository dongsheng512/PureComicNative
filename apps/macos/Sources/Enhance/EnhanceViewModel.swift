import AppKit
import DaemonClient
import DesignSystem
import Foundation
import Observation
import UniformTypeIdentifiers
import UserNotifications

@MainActor
private enum JobNotificationHelper {
    private static var requestedAuth = false

    private static var canUseNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    static func requestAuthorizationIfNeeded() {
        guard canUseNotifications, !requestedAuth else { return }
        requestedAuth = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func notifyCompletion(title: String, body: String, jobId: String) {
        guard canUseNotifications else { return }
        requestAuthorizationIfNeeded()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(
            identifier: "purecomic-job-\(jobId)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(req)
    }
}

@MainActor
@Observable
public final class EnhanceViewModel {
    public let client: DaemonClient
    public var onOpenOutput: ((_ outputPath: String, _ title: String, _ jobId: String?) async -> Void)?
    public var onNavigateToJobs: (() -> Void)?

    // Studio State
    public var sourcePath: String = ""
    public var outputDir: String = ""
    public var selectedEngineId: String = "apisr-coreml"
    public var preset: String = "balanced"
    public var scale: UInt8 = 2
    public var noiseLevel: Int8 = 0
    public var container: String = "cbz"
    public var imageFormat: String = "jpeg"
    public var jpegQuality: UInt8 = 92 {
        didSet {
            if !isApplyingPreset {
                hasManualJpegQuality = true
            }
        }
    }
    public var hasManualJpegQuality: Bool = false
    public var outputMaxSide: UInt32 = 3200

    public var engines: [EngineInfo] = []
    public var validation: ValidateResult?
    public var resumeHint: ResumeHint?
    public var diskEstimate: DiskEstimate?
    public var isSubmitting: Bool = false

    // R1 Preview State
    public var previewPageNumber: Int = 1
    public var previewResult: PreviewResult?
    public var beforeImage: NSImage?
    public var afterImage: NSImage?
    public var isPreviewing: Bool = false

    // Jobs Queue State
    public var jobs: [JobStatus] = []
    public var isLoadingJobs: Bool = false

    // Cache Manager State
    public var cacheOverview: CacheOverview?
    public var bookCaches: [BookCacheEntry] = []
    public var groupEntries: [CacheGroupId: [CacheEntry]] = [:]
    public var isLoadingCache: Bool = false
    public var isClearingCache: Bool = false
    public var lastCacheFeedback: String?

    // Diagnostics State
    public var doctorReport: DoctorReport?
    public var isLoadingDoctor: Bool = false
    public var isExportingDiagnostics: Bool = false
    public var lastExportPath: String?

    public var bannerMessage: String?
    public var errorMessage: String?

    private var estimateTask: Task<Void, Never>?
    private var deferredPreviewCleanupTask: Task<Void, Never>?
    private var isApplyingPreset: Bool = false
    private var sourceGeneration: UInt64 = 0
    private var estimateGeneration: UInt64 = 0
    private var previewGeneration: UInt64 = 0

    public init(client: DaemonClient) {
        self.client = client
    }

    public var engineProfiles: [EngineProfile] {
        EngineCatalog.profiles(from: engines)
    }

    public var selectedProfile: EngineProfile {
        EngineCatalog.profile(id: selectedEngineId, in: engines)
    }

    public var activeJobCount: Int {
        jobs.filter { EnhanceFormatters.isJobActive($0.state) }.count
    }

    public func loadInitialStudioData() async {
        if engines.isEmpty {
            if let list = try? await client.listEngines() {
                engines = list
            }
        }
        let profiles = engineProfiles
        let normalized = EngineCatalog.normalizeEngineId(selectedEngineId)
        if let match = profiles.first(where: { $0.id == normalized && $0.available }) {
            selectEngine(match.id)
        } else if let first = profiles.first(where: { $0.available }) {
            selectEngine(first.id)
        }
        await refreshJobs()
    }

    public func selectEngine(_ id: String) {
        let normalized = EngineCatalog.normalizeEngineId(id)
        selectedEngineId = normalized
        let profile = EngineCatalog.profile(id: normalized, in: engines)
        scale = profile.clampedScale(scale)
        if let clampedNoise = profile.clampedNoise(noiseLevel) {
            noiseLevel = clampedNoise
        }
        scheduleEstimateRefresh()
    }

    public static func recommendedJpegQuality(for preset: String) -> UInt8 {
        switch preset {
        case "fast": return 86
        case "quality": return 95
        default: return 92
        }
    }

    public func applyPreset(_ newPreset: String) {
        preset = newPreset
        if !hasManualJpegQuality {
            isApplyingPreset = true
            jpegQuality = Self.recommendedJpegQuality(for: newPreset)
            isApplyingPreset = false
        }
        scheduleEstimateRefresh()
    }

    public func setManualJpegQuality(_ value: UInt8) {
        hasManualJpegQuality = true
        jpegQuality = min(100, max(70, value))
        scheduleEstimateRefresh()
    }

    public func scheduleEstimateRefresh() {
        guard !sourcePath.isEmpty else { return }
        estimateTask?.cancel()
        estimateTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            await self.refreshEstimate()
        }
    }

    public func pickSource() async {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "选择要整本增强的漫画文件或文件夹"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        await prepareSource(url.path)
    }

    public func pickMultipleAndEnqueue() async {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "选择多本漫画加入增强队列"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        if panel.urls.count == 1 {
            await prepareSource(panel.urls[0].path)
        } else {
            if sourcePath.isEmpty {
                await prepareSource(panel.urls[0].path)
            }
            await enqueueBatch(paths: panel.urls.map(\.path))
        }
    }

    public func pickOutputDir() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "选择输出目录"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        outputDir = url.path
        Task { await refreshEstimate() }
    }

    public func handleSourceDrop(providers: [NSItemProvider]) -> Bool {
        let typeId = UTType.fileURL.identifier
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(typeId) }
        guard !matching.isEmpty else { return false }
        Task { @MainActor [weak self] in
            guard let self else { return }
            var urls: [URL] = []
            for provider in matching {
                if let url = await Self.loadFileURL(from: provider) {
                    urls.append(url)
                }
            }
            guard !urls.isEmpty else { return }
            if urls.count == 1 {
                await self.prepareSource(urls[0].path)
            } else {
                if self.sourcePath.isEmpty {
                    await self.prepareSource(urls[0].path)
                }
                await self.enqueueBatch(paths: urls.map(\.path))
            }
        }
        return true
    }

    private static func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                var resolved: URL?
                if let data = item as? Data {
                    resolved = URL(dataRepresentation: data, relativeTo: nil)
                } else if let url = item as? URL {
                    resolved = url
                } else if let str = item as? String {
                    resolved = URL(string: str) ?? URL(fileURLWithPath: str)
                }
                continuation.resume(returning: resolved)
            }
        }
    }

    public func clearPreviewMedia() {
        deferredPreviewCleanupTask?.cancel()
        deferredPreviewCleanupTask = nil
        let hadMedia = (beforeImage != nil || afterImage != nil || previewResult != nil)
        previewResult = nil
        beforeImage = nil
        afterImage = nil
        if hadMedia {
            MemoryPressureHelper.reclaimMallocPages()
        }
    }

    public func scheduleDeferredPreviewCleanup(delaySeconds: UInt64 = 60) {
        deferredPreviewCleanupTask?.cancel()
        guard beforeImage != nil || afterImage != nil || previewResult != nil else { return }
        deferredPreviewCleanupTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled, let self else { return }
            self.clearPreviewMedia()
        }
    }

    public func cancelDeferredPreviewCleanup() {
        deferredPreviewCleanupTask?.cancel()
        deferredPreviewCleanupTask = nil
    }

    public func prepareSource(_ path: String) async {
        sourceGeneration &+= 1
        estimateGeneration &+= 1
        previewGeneration &+= 1
        let gen = sourceGeneration
        estimateTask?.cancel()

        sourcePath = path
        if outputDir.isEmpty {
            outputDir = URL(fileURLWithPath: path).deletingLastPathComponent().path
        }
        previewPageNumber = 1
        validation = nil
        resumeHint = nil
        diskEstimate = nil
        previewResult = nil
        beforeImage = nil
        afterImage = nil
        isPreviewing = false
        errorMessage = nil

        if engines.isEmpty {
            await loadInitialStudioData()
            guard sourceGeneration == gen, sourcePath == path else { return }
        }

        do {
            async let valReq = client.validateSource(path: path)
            async let resReq = client.probeResume(path: path)
            let (val, hint) = try await (valReq, resReq)
            guard sourceGeneration == gen, sourcePath == path else { return }
            validation = val
            resumeHint = hint
            await refreshEstimate()
        } catch {
            guard sourceGeneration == gen, sourcePath == path else { return }
            errorMessage = error.localizedDescription
        }
    }

    public func refreshEstimate() async {
        guard !sourcePath.isEmpty else { return }
        let src = sourcePath
        let srcGen = sourceGeneration
        estimateGeneration &+= 1
        let estGen = estimateGeneration

        let profile = selectedProfile
        let effScale = profile.clampedScale(scale)
        do {
            let est = try await client.estimateDiskUsage(
                path: src,
                scale: effScale,
                engine: profile.id,
                imageFormat: imageFormat,
                outputDir: outputDir.isEmpty ? nil : outputDir,
                jpegQuality: jpegQuality,
                outputMaxSide: outputMaxSide == 0 ? nil : outputMaxSide
            )
            guard estimateGeneration == estGen, sourceGeneration == srcGen, sourcePath == src else { return }
            diskEstimate = est
        } catch {
            // Keep prior estimate if transient error
        }
    }

    public func generatePreview() async {
        guard !sourcePath.isEmpty else { return }
        let src = sourcePath
        let srcGen = sourceGeneration
        previewGeneration &+= 1
        let prevGen = previewGeneration
        isPreviewing = true
        errorMessage = nil
        defer {
            if previewGeneration == prevGen {
                isPreviewing = false
            }
        }

        let profile = selectedProfile
        let pageIdx = UInt32(max(0, previewPageNumber - 1))
        let opts = EnhanceOptionsDto(
            preset: preset,
            scale: profile.clampedScale(scale),
            noiseLevel: profile.clampedNoise(noiseLevel),
            engine: profile.id
        )

        do {
            let res = try await client.previewPage(source: src, pageIndex: pageIdx, options: opts)
            guard previewGeneration == prevGen, sourceGeneration == srcGen, sourcePath == src else { return }
            let beforeURL = res.beforeDataUrl
            let afterURL = res.afterDataUrl
            let decoded = await Task.detached(priority: .userInitiated) {
                (
                    before: EnhanceFormatters.decodeDataURLCGImage(beforeURL),
                    after: EnhanceFormatters.decodeDataURLCGImage(afterURL)
                )
            }.value
            guard previewGeneration == prevGen, sourceGeneration == srcGen, sourcePath == src else { return }
            previewResult = res
            beforeImage = decoded.before.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            afterImage = decoded.after.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
        } catch {
            guard previewGeneration == prevGen, sourceGeneration == srcGen, sourcePath == src else { return }
            errorMessage = error.localizedDescription
        }
    }

    public func submitJob() async {
        guard !sourcePath.isEmpty, !isSubmitting else { return }
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        JobNotificationHelper.requestAuthorizationIfNeeded()

        let profile = selectedProfile
        let effScale = profile.clampedScale(scale)
        let effNoise = profile.clampedNoise(noiseLevel)
        let targetDir = outputDir.isEmpty
            ? URL(fileURLWithPath: sourcePath).deletingLastPathComponent().path
            : outputDir

        let req = CreateJobRequest(
            source: sourcePath,
            engine: profile.id,
            preset: preset,
            output: OutputOptionsDto(
                dir: targetDir,
                container: container,
                imageFormat: imageFormat,
                jpegQuality: jpegQuality,
                outputMaxSide: outputMaxSide == 0 ? nil : outputMaxSide
            ),
            enhance: EnhanceDto(
                scale: effScale,
                noiseLevel: effNoise
            )
        )

        do {
            let created = try await client.createJob(req)
            bannerMessage = created.resumed
                ? "已续跑任务：第 \(created.nextPage)/\(created.pagesTotal) 页起"
                : "已创建整本增强任务（共 \(created.pagesTotal) 页）"
            await refreshJobs()
            onNavigateToJobs?()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func enqueueBatch(paths: [String]) async {
        guard !paths.isEmpty, !isSubmitting else { return }
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        JobNotificationHelper.requestAuthorizationIfNeeded()

        if engines.isEmpty {
            await loadInitialStudioData()
        }
        let profile = selectedProfile
        let effScale = profile.clampedScale(scale)
        let effNoise = profile.clampedNoise(noiseLevel)

        var createdCount = 0
        for path in paths {
            let targetDir = outputDir.isEmpty
                ? URL(fileURLWithPath: path).deletingLastPathComponent().path
                : outputDir
            let req = CreateJobRequest(
                source: path,
                engine: profile.id,
                preset: preset,
                output: OutputOptionsDto(
                    dir: targetDir,
                    container: container,
                    imageFormat: imageFormat,
                    jpegQuality: jpegQuality,
                    outputMaxSide: outputMaxSide == 0 ? nil : outputMaxSide
                ),
                enhance: EnhanceDto(
                    scale: effScale,
                    noiseLevel: effNoise
                )
            )
            do {
                _ = try await client.createJob(req)
                createdCount += 1
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        if createdCount > 0 {
            bannerMessage = "已批量加入 \(createdCount) 个增强任务"
            await refreshJobs()
            onNavigateToJobs?()
        }
    }

    // MARK: - Jobs Queue

    public func refreshJobs() async {
        isLoadingJobs = true
        defer { isLoadingJobs = false }
        do {
            jobs = try await client.listJobs()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func handleProgress(_ ev: JobProgressEvent) {
        if let idx = jobs.firstIndex(where: { $0.jobId == ev.jobId }) {
            let wasActive = EnhanceFormatters.isJobActive(jobs[idx].state)
            let bookName = URL(fileURLWithPath: jobs[idx].source).lastPathComponent
            jobs[idx].stage = ev.stage
            jobs[idx].pagesDone = ev.pagesDone
            jobs[idx].pagesTotal = ev.pagesTotal
            jobs[idx].etaSec = ev.etaSec
            jobs[idx].message = ev.message
            if ev.stage == "done" || ev.stage == "failed" || ev.stage == "cancelled" {
                jobs[idx].state = switch ev.stage {
                case "done": "completed"
                case "failed": "failed"
                default: "cancelled"
                }
                jobs[idx].etaSec = nil
                if wasActive && ev.stage == "done" {
                    JobNotificationHelper.notifyCompletion(
                        title: "整本增强已完成",
                        body: "「\(bookName)」共 \(ev.pagesTotal) 页已处理完成",
                        jobId: ev.jobId
                    )
                } else if wasActive && ev.stage == "failed" {
                    JobNotificationHelper.notifyCompletion(
                        title: "整本增强失败",
                        body: "「\(bookName)」处理中断：\(ev.message ?? "请检查任务队列")",
                        jobId: ev.jobId
                    )
                }
                Task { await refreshJobs() }
            }
        } else {
            Task { await refreshJobs() }
        }
    }

    public func retryJob(_ jobId: String) async {
        do {
            _ = try await client.retryJob(jobId: jobId)
            bannerMessage = "已重新排队任务"
            await refreshJobs()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func cancelJob(_ jobId: String) async {
        do {
            try await client.cancelJob(jobId: jobId)
            await refreshJobs()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func removeJob(_ jobId: String) async {
        do {
            try await client.removeJob(jobId: jobId)
            jobs.removeAll { $0.jobId == jobId }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func clearFinishedJobs() async {
        do {
            let res = try await client.clearFinishedJobs()
            bannerMessage = "已清理 \(res.removed) 个已结束任务"
            await refreshJobs()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func revealInFinder(_ path: String) {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            let parent = url.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: parent.path) {
                NSWorkspace.shared.open(parent)
            } else {
                errorMessage = "文件与所在目录均不存在"
            }
        }
    }

    // MARK: - Cache Manager

    public func refreshCache() async {
        isLoadingCache = true
        defer { isLoadingCache = false }
        do {
            async let ovReq = client.cacheOverview()
            async let booksReq = client.cacheBookEntries()
            let (ov, books) = try await (ovReq, booksReq)
            cacheOverview = ov
            bookCaches = books
            groupEntries.removeAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func loadGroupEntries(_ id: CacheGroupId) async {
        guard groupEntries[id] == nil else { return }
        if let list = try? await client.cacheGroupEntries(id: id) {
            groupEntries[id] = list
        }
    }

    public func clearCacheGroup(_ id: CacheGroupId) async {
        isClearingCache = true
        defer { isClearingCache = false }
        do {
            let res = try await client.clearCacheGroup(id: id)
            let msg = "已清理 \(res.removed) 项，释放 \(EnhanceFormatters.formatBytes(res.bytesFreed))"
            lastCacheFeedback = msg
            bannerMessage = msg
            await refreshCache()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func clearAllReclaimableCaches() async {
        guard let groups = cacheOverview?.groups else { return }
        let targets = groups.filter { !$0.busy && $0.reclaimBytes > 0 }
        guard !targets.isEmpty else { return }
        isClearingCache = true
        defer { isClearingCache = false }

        var totalRemoved: UInt64 = 0
        var totalFreed: UInt64 = 0
        for group in targets {
            do {
                let res = try await client.clearCacheGroup(id: group.id)
                totalRemoved += UInt64(res.removed)
                totalFreed += res.bytesFreed
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        let msg = "已释放 \(totalRemoved) 项缓存，共腾出 \(EnhanceFormatters.formatBytes(totalFreed))"
        lastCacheFeedback = msg
        bannerMessage = msg
        await refreshCache()
    }

    public func clearCacheEntry(group: CacheGroupId, key: String) async {
        isClearingCache = true
        defer { isClearingCache = false }
        do {
            let res = try await client.clearCacheEntry(id: group, key: key)
            let msg = "已释放 \(EnhanceFormatters.formatBytes(res.bytesFreed))"
            lastCacheFeedback = msg
            bannerMessage = msg
            await refreshCache()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func clearBookCache(_ entry: BookCacheEntry) async {
        isClearingCache = true
        defer { isClearingCache = false }
        let parts = entry.parts.map { CachePartRef(group: $0.group, key: $0.key) }
        do {
            let res = try await client.clearBookCache(parts: parts)
            let msg = "已清理「\(entry.title ?? entry.key)」，释放 \(EnhanceFormatters.formatBytes(res.bytesFreed))"
            lastCacheFeedback = msg
            bannerMessage = msg
            await refreshCache()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Diagnostics

    public func refreshDoctor() async {
        isLoadingDoctor = true
        defer { isLoadingDoctor = false }
        do {
            doctorReport = try await client.doctor()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func exportDiagnostics() async {
        isExportingDiagnostics = true
        defer { isExportingDiagnostics = false }
        do {
            let res = try await client.exportDiagnostics()
            lastExportPath = res.zipPath
            bannerMessage = "诊断包已导出：\(URL(fileURLWithPath: res.zipPath).lastPathComponent)"
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
