import DaemonClient
import DesignSystem
import Enhance
import Foundation
import Library
import Observation
import Reader

public enum AppRoute: Equatable, Sendable {
    case library
    case reader
}

public enum MainTab: String, CaseIterable, Identifiable, Sendable {
    case library
    case enhance

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .library: return L10n.tr("tab.library", fallback: "书库")
        case .enhance: return L10n.tr("tab.enhance", fallback: "增强")
        }
    }
}

@MainActor
@Observable
public final class AppCoordinator {
    public let client: DaemonClient
    public let libraryVM: LibraryViewModel
    public let readerVM: ReaderViewModel
    public let enhanceVM: EnhanceViewModel

    public var route: AppRoute = .library
    public var mainTab: MainTab = .library {
        didSet {
            guard oldValue != mainTab else { return }
            handleMainTabChanged(from: oldValue, to: mainTab)
        }
    }
    public var showJobsPopover: Bool = false
    public var isSearchExpanded: Bool = false

    public var appearance: AppAppearance {
        didSet { appearance.save() }
    }
    public var language: AppLanguage {
        didSet { language.save() }
    }

    public var daemonPid: Int32?
    public var daemonProtocolVersion: Int?
    public var protocolWarning: String?
    public var restartCount: Int = 0
    public var daemonStatusText: String = "正在启动守护进程..."

    private var eventTask: Task<Void, Never>?
    private var idleRecycleLoopTask: Task<Void, Never>?
    private var scheduledRecycleTask: Task<Void, Never>?
    private var deferredEnhanceUnloadTask: Task<Void, Never>?
    private var pendingOpenURLs: [URL] = []
    private var isStarted = false

    public init() {
        let client = DaemonClient()
        self.client = client
        self.libraryVM = LibraryViewModel(client: client)
        self.readerVM = ReaderViewModel(client: client)
        self.enhanceVM = EnhanceViewModel(client: client)
        self.appearance = AppAppearance.load()
        self.language = AppLanguage.load()

        self.libraryVM.onOpenBook = { [weak self] entry, sourcePath, title, jobId in
            guard let self else { return }
            self.releaseTransientMemoryForReader()
            self.route = .reader
            await self.readerVM.open(entry: entry, sourcePath: sourcePath, title: title, jobId: jobId)
        }

        self.libraryVM.onEnhanceBook = { [weak self] entry in
            guard let self else { return }
            self.route = .library
            self.mainTab = .enhance
            Task { await self.enhanceVM.prepareSource(entry.path) }
        }

        self.libraryVM.onEnhanceBooks = { [weak self] entries in
            guard let self, !entries.isEmpty else { return }
            self.route = .library
            self.mainTab = .enhance
            Task {
                if self.enhanceVM.sourcePath.isEmpty {
                    await self.enhanceVM.prepareSource(entries[0].path)
                }
                await self.enhanceVM.enqueueBatch(paths: entries.map(\.path))
            }
        }

        self.enhanceVM.onOpenOutput = { [weak self] outputPath, title, jobId in
            guard let self else { return }
            self.showJobsPopover = false
            self.releaseTransientMemoryForReader()
            self.route = .reader
            await self.readerVM.open(entry: nil, sourcePath: outputPath, title: title, jobId: jobId)
        }

        self.enhanceVM.onNavigateToJobs = { [weak self] in
            self?.showJobsPopover = true
        }

        self.readerVM.onBackToLibrary = { [weak self] in
            guard let self else { return }
            self.route = .library
            await self.libraryVM.loadLibrary()
            self.scheduleDaemonRecycleCheck(delaySeconds: 8)
        }
    }

    public func start() async {
        guard !isStarted else { return }
        do {
            try await client.start()
            daemonPid = await client.currentPid()
            listenEvents()
            let ping = try await client.ping()
            daemonPid = ping.pid
            daemonProtocolVersion = ping.protocolVersion
            do {
                try await client.verifyProtocolVersion(ping.protocolVersion)
                protocolWarning = nil
                daemonStatusText = "Daemon PID \(ping.pid)"
            } catch {
                protocolWarning = error.localizedDescription
                daemonStatusText = error.localizedDescription
                isStarted = true
                return
            }
            startIdleRecycleLoop()
            isStarted = true

            await libraryVM.loadLibrary()
            await libraryVM.syncWatchFolders()
            await enhanceVM.refreshJobs()

            if !pendingOpenURLs.isEmpty {
                let urls = pendingOpenURLs
                pendingOpenURLs.removeAll()
                await libraryVM.handleExternalOpen(urls: urls)
            }
        } catch {
            daemonStatusText = "守护进程启动失败: \(error.localizedDescription)"
        }
    }

    public func prepareForTermination() {
        eventTask?.cancel()
        eventTask = nil
        idleRecycleLoopTask?.cancel()
        idleRecycleLoopTask = nil
        scheduledRecycleTask?.cancel()
        scheduledRecycleTask = nil
        deferredEnhanceUnloadTask?.cancel()
        deferredEnhanceUnloadTask = nil
        daemonPid = nil
    }

    public var activeWholeBookJobCount: Int {
        enhanceVM.activeJobCount
    }

    public var isReaderEnhancing: Bool {
        readerVM.isEnhancing
    }

    public var isLibraryImporting: Bool {
        libraryVM.isImportingBatch
    }

    public var hasActiveBackgroundWork: Bool {
        AppTerminationPolicy.hasActiveBackgroundWork(
            wholeBookJobs: activeWholeBookJobCount,
            readerEnhancing: isReaderEnhancing,
            libraryImporting: isLibraryImporting
        )
    }

    public func shutdown(graceTimeout: TimeInterval = 0.35) async {
        prepareForTermination()
        await client.stop(graceTimeout: graceTimeout)
    }

    private var hasActiveEnhanceJobs: Bool {
        activeWholeBookJobCount > 0 || readerVM.isEnhancing
    }

    private func handleMainTabChanged(from oldTab: MainTab, to newTab: MainTab) {
        if newTab == .enhance {
            deferredEnhanceUnloadTask?.cancel()
            deferredEnhanceUnloadTask = nil
            enhanceVM.cancelDeferredPreviewCleanup()
        } else if oldTab == .enhance {
            enhanceVM.scheduleDeferredPreviewCleanup(delaySeconds: 60)
            deferredEnhanceUnloadTask?.cancel()
            deferredEnhanceUnloadTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { return }
                guard self.route == .library, self.mainTab != .enhance, !self.hasActiveEnhanceJobs else { return }
                try? await self.client.unloadReaderModels()
                await self.recycleDaemonIfIdle()
            }
        }
    }

    private func releaseTransientMemoryForReader() {
        deferredEnhanceUnloadTask?.cancel()
        deferredEnhanceUnloadTask = nil
        enhanceVM.clearPreviewMedia()
        if CoverImageCache.shared.estimatedCostBytes > 16 * 1024 * 1024 {
            CoverImageCache.shared.removeAll()
        }
    }

    private func scheduleDaemonRecycleCheck(delaySeconds: UInt64) {
        scheduledRecycleTask?.cancel()
        scheduledRecycleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled, let self else { return }
            await self.recycleDaemonIfIdle()
        }
    }

    private func startIdleRecycleLoop() {
        idleRecycleLoopTask?.cancel()
        idleRecycleLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(45))
                guard !Task.isCancelled, let self else { break }
                await self.recycleDaemonIfIdle()
            }
        }
    }

    private func recycleDaemonIfIdle() async {
        guard route == .library, !hasActiveEnhanceJobs else { return }
        if await client.recycleIfIdleAndBloated() {
            if let pid = await client.currentPid() {
                daemonPid = pid
                daemonStatusText = "Daemon PID \(pid)"
            }
        }
    }

    public func handleOpenURLs(_ urls: [URL]) async {
        guard isStarted else {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }
        await libraryVM.handleExternalOpen(urls: urls)
    }

    private func listenEvents() {
        eventTask?.cancel()
        eventTask = Task { [weak self] in
            guard let self else { return }
            for await event in client.events {
                if Task.isCancelled { break }
                switch event {
                case .ready(let payload):
                    self.daemonPid = payload.pid
                    self.daemonProtocolVersion = payload.protocolVersion
                    if payload.protocolVersion != DaemonProtocol.supportedVersion {
                        let msg = DaemonClientError.protocolVersionMismatch(
                            expected: DaemonProtocol.supportedVersion,
                            actual: payload.protocolVersion
                        ).localizedDescription
                        self.protocolWarning = msg
                        self.daemonStatusText = msg
                    } else {
                        self.protocolWarning = nil
                        self.daemonStatusText = "Daemon PID \(payload.pid)"
                    }
                case .crashed(let status):
                    self.restartCount = await self.client.getRestartCount()
                    self.daemonStatusText = "Daemon 异常退出 (\(status))，恢复中..."
                case .restarted(let pid):
                    self.daemonPid = pid
                    self.restartCount = await self.client.getRestartCount()
                    self.daemonStatusText = "Daemon 已恢复 (PID \(pid))"
                case .progress(let ev):
                    self.enhanceVM.handleProgress(ev)
                    self.daemonStatusText = "任务进度 \(ev.pagesDone)/\(ev.pagesTotal)"
                }
            }
        }
    }
}
