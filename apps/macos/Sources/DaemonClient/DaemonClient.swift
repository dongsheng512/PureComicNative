import Darwin
import Foundation
import OSLog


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

public enum AppTerminationPolicy {
    public static func hasActiveBackgroundWork(
        wholeBookJobs: Int,
        readerEnhancing: Bool,
        libraryImporting: Bool
    ) -> Bool {
        wholeBookJobs > 0 || readerEnhancing || libraryImporting
    }

    public static func shouldTerminateAfterLastWindowClosed(
        wholeBookJobs: Int,
        readerEnhancing: Bool = false,
        libraryImporting: Bool = false
    ) -> Bool {
        !hasActiveBackgroundWork(
            wholeBookJobs: wholeBookJobs,
            readerEnhancing: readerEnhancing,
            libraryImporting: libraryImporting
        )
    }

    public static func shouldConfirmQuit(
        wholeBookJobs: Int,
        readerEnhancing: Bool = false,
        libraryImporting: Bool = false
    ) -> Bool {
        hasActiveBackgroundWork(
            wholeBookJobs: wholeBookJobs,
            readerEnhancing: readerEnhancing,
            libraryImporting: libraryImporting
        )
    }

    public static func shutdownGraceTimeout(hasActiveWork: Bool) -> TimeInterval {
        hasActiveWork ? 7.0 : 0.35
    }

    public static func shouldTerminateAfterLastWindowClosed(activeWholeBookJobs: Int) -> Bool {
        shouldTerminateAfterLastWindowClosed(wholeBookJobs: activeWholeBookJobs)
    }

    public static func shouldConfirmQuit(activeWholeBookJobs: Int) -> Bool {
        shouldConfirmQuit(wholeBookJobs: activeWholeBookJobs)
    }

    public static func shutdownGraceTimeout(activeWholeBookJobs: Int) -> TimeInterval {
        shutdownGraceTimeout(hasActiveWork: activeWholeBookJobs > 0)
    }
}

private struct PendingRequest {
    let continuation: CheckedContinuation<Data, Error>
    let timeoutTask: Task<Void, Never>?
}

public actor DaemonClient {
    private let explicitBinaryURL: URL?
    private let explicitWorkRoot: URL?
    private let explicitResourcesDir: URL?
    private let allowMock: Bool
    private let defaultRequestTimeout: TimeInterval?
    private let logger = Logger(subsystem: "app.comic.enhance.dev", category: "DaemonClient")

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutReader: PipeLineStream?
    private var stderrReader: PipeLineStream?
    private var stdoutTask: Task<Void, Never>?
    private var stderrTask: Task<Void, Never>?

    private var nextRequestId: UInt64 = 1
    private var pending: [UInt64: PendingRequest] = [:]
    private var intentionalStop = false
    private var restartCount = 0
    var protocolMismatchError: DaemonClientError?
    var negotiatedProtocolVersion: Int?

    private var eventContinuation: AsyncStream<DaemonEvent>.Continuation?
    public nonisolated let events: AsyncStream<DaemonEvent>

    public init(
        binaryURL: URL? = nil,
        workRoot: URL? = nil,
        resourcesDir: URL? = nil,
        allowMock: Bool = false,
        defaultRequestTimeout: TimeInterval? = nil
    ) {
        self.explicitBinaryURL = binaryURL
        self.explicitWorkRoot = workRoot
        self.explicitResourcesDir = resourcesDir
        self.allowMock = allowMock
        self.defaultRequestTimeout = defaultRequestTimeout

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

    public func stop(graceTimeout: TimeInterval = 0.25) async {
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
            // Give the daemon a brief moment to drain & exit cleanly on stdin EOF.
            let deadline = Date().addingTimeInterval(max(0.05, graceTimeout))
            while proc.isRunning && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            if proc.isRunning {
                proc.terminate()
                let termDeadline = Date().addingTimeInterval(0.5)
                while proc.isRunning && Date() < termDeadline {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                if proc.isRunning {
                    Darwin.kill(proc.processIdentifier, SIGKILL)
                }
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


    // MARK: - Core RPC Transport

    public func pendingRequestCount() -> Int {
        pending.count
    }

    public static func defaultTimeout(for method: String) -> TimeInterval {
        switch method {
        case "system.ping",
             "engine.list",
             "engine.status",
             "engine.list_gpus",
             "job.list",
             "job.get",
             "job.cancel",
             "job.probe_resume",
             "reader.cancel_enhance",
             "reader.enhance_cache_stats",
             "reader.lookup_enhance_pages",
             "library.touch",
             "library.remove_entry",
             "system.validate_external_open_path":
            return 15
        case let m where m.hasPrefix("library.collection."):
            return 15
        case "engine.preview_page",
             "reader.enhance_pages",
             "reader.preheat_engine",
             "reader.prepare_pages",
             "reader.state",
             "library.import_paths",
             "library.add_path",
             "library.preview_scan",
             "library.list",
             "engine.validate_source",
             "engine.estimate_disk_usage",
             "job.create",
             "job.retry",
             "job.remove",
             "job.clear_finished",
             "system.doctor",
             "system.export_diagnostics":
            return 180
        case let m where m.hasPrefix("cache."):
            return 180
        default:
            return 30
        }
    }

    func call<Params: Encodable, ResultType: Decodable>(
        method: String,
        params: Params,
        timeout: TimeInterval? = nil,
        as type: ResultType.Type
    ) async throws -> ResultType {
        try Task.checkCancellation()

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
        let effectiveTimeout = timeout ?? defaultRequestTimeout ?? Self.defaultTimeout(for: method)

        let envelope = RpcRequestEnvelope(id: id, method: method, params: params)
        var payload = try JSONEncoder().encode(envelope)
        payload.append(0x0A) // '\n'

        let responseData: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(effectiveTimeout))
                    guard !Task.isCancelled else { return }
                    await self?.failPending(
                        id: id,
                        with: DaemonClientError.timedOut(method: method, seconds: effectiveTimeout)
                    )
                }
                pending[id] = PendingRequest(continuation: continuation, timeoutTask: timeoutTask)
                do {
                    try stdinHandle.write(contentsOf: payload)
                } catch {
                    failPending(id: id, with: error)
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.failPending(id: id, with: CancellationError())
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
            resolvePending(id: id, data: data)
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

    private func resolvePending(id: UInt64, data: Data) {
        guard let req = pending.removeValue(forKey: id) else { return }
        req.timeoutTask?.cancel()
        req.continuation.resume(returning: data)
    }

    private func failPending(id: UInt64, with error: Error) {
        guard let req = pending.removeValue(forKey: id) else { return }
        req.timeoutTask?.cancel()
        req.continuation.resume(throwing: error)
    }

    private func failAllPending(with error: Error) {
        let inflight = pending
        pending.removeAll()
        for (_, req) in inflight {
            req.timeoutTask?.cancel()
            req.continuation.resume(throwing: error)
        }
    }
}
