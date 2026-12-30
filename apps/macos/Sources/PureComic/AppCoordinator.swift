import AppKit
import DaemonClient
import DesignSystem
import Enhance
import Foundation
import Library
import Observation
import Reader
import SwiftUI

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
        didSet {
            appearance.save()
            appearance.applyToApp()
        }
    }
    public var language: AppLanguage {
        didSet { language.save() }
    }

    public var daemonPid: Int32?
    public var daemonProtocolVersion: Int?
    public var protocolWarning: String?
    public var restartCount: Int = 0
    public var daemonStatusText: String = "正在启动守护进程..."

    public weak var hostWindow: NSWindow?

    private static let libraryWindowSizeKey = "comic.window.size.library"
    private static let readerWindowSizeKey = "comic.window.size.reader"
    private static let libraryMinSize = CGSize(width: 900, height: 600)
    private static let readerMinSize = CGSize(width: 480, height: 420)
    private var libraryWindowSize: CGSize?
    private var readerWindowSize: CGSize?

    private var eventTask: Task<Void, Never>?
    private var idleRecycleLoopTask: Task<Void, Never>?
    private var scheduledRecycleTask: Task<Void, Never>?
    private var deferredEnhanceUnloadTask: Task<Void, Never>?
    private var libraryRefreshAfterTransitionTask: Task<Void, Never>?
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
        self.libraryWindowSize = Self.loadWindowSize(forKey: Self.libraryWindowSizeKey)
        self.readerWindowSize = Self.loadWindowSize(forKey: Self.readerWindowSizeKey)

        self.libraryVM.onOpenBook = { [weak self] entry, sourcePath, title, jobId in
            guard let self else { return }
            let context = self.makeCollectionContext(for: entry)
            self.releaseTransientMemoryForReader()
            self.transitionToReader()
            await self.readerVM.open(
                entry: entry,
                sourcePath: sourcePath,
                title: title,
                jobId: jobId,
                collectionContext: context
            )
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
            let matchedEntry = self.libraryVM.entries.first {
                $0.outputPath == outputPath || $0.path == outputPath
            }
            let context = self.makeCollectionContext(for: matchedEntry)
            self.showJobsPopover = false
            self.releaseTransientMemoryForReader()
            self.transitionToReader()
            await self.readerVM.open(
                entry: nil,
                sourcePath: outputPath,
                title: title,
                jobId: jobId,
                collectionContext: context
            )
        }

        self.readerVM.onSwitchVolume = { [weak self] targetEntry in
            guard let self else { return }
            let prevSource = self.readerVM.sourcePath
            let prevPage = UInt32(max(0, self.readerVM.pageIndex))
            let prevShouldTouch = !prevSource.isEmpty
            let sourcePath: String
            if !targetEntry.missing {
                sourcePath = targetEntry.path
            } else if let out = targetEntry.outputPath, !out.isEmpty {
                sourcePath = out
            } else {
                sourcePath = targetEntry.path
            }
            let context = self.makeCollectionContext(for: targetEntry)
            if prevShouldTouch {
                let client = self.client
                Task {
                    try? await client.touchLibrary(path: prevSource, page: prevPage)
                }
            }
            await self.readerVM.open(
                entry: targetEntry,
                sourcePath: sourcePath,
                title: targetEntry.title,
                jobId: targetEntry.jobId,
                collectionContext: context
            )
        }

        self.enhanceVM.onNavigateToJobs = { [weak self] in
            self?.showJobsPopover = true
        }

        self.readerVM.onBackToLibrary = { [weak self] in
            guard let self else { return }
            let smartSaved = self.readerVM.smartWindow.takeSavedFrame()
            self.transitionToLibrary(smartSavedFrame: smartSaved)
            self.libraryRefreshAfterTransitionTask?.cancel()
            self.libraryRefreshAfterTransitionTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(260))
                guard !Task.isCancelled, let self, self.route == .library else { return }
                await self.libraryVM.loadLibrary()
                self.scheduleDaemonRecycleCheck(delaySeconds: 8)
            }
        }

        self.readerVM.onRecordReadTime = { [weak self] path, seconds in
            await self?.libraryVM.recordReadTime(path: path, seconds: seconds)
        }
    }

    public func attachHostWindow(_ window: NSWindow) {
        guard hostWindow !== window else { return }
        hostWindow = window
        if !window.styleMask.contains(.fullScreen) {
            window.contentMinSize = route == .reader ? Self.readerMinSize : Self.libraryMinSize
        }
    }

    private func makeCollectionContext(for entry: LibraryEntry?) -> ReaderCollectionContext? {
        guard let entry,
              let collection = libraryVM.collections.first(where: { $0.entryIds.contains(entry.id) }) else {
            return nil
        }
        let byId = Dictionary(uniqueKeysWithValues: libraryVM.entries.map { ($0.id, $0) })
        let volumes = collection.entryIds.compactMap { byId[$0] }
        guard let currentIndex = volumes.firstIndex(where: { $0.id == entry.id }) else {
            return nil
        }
        return ReaderCollectionContext(
            collectionId: collection.id,
            collectionTitle: collection.title,
            volumes: volumes,
            currentIndex: currentIndex
        )
    }

    private func transitionToReader() {
        libraryRefreshAfterTransitionTask?.cancel()
        libraryRefreshAfterTransitionTask = nil
        let window = hostWindow ?? readerVM.hostWindow
        if let window, !window.styleMask.contains(.fullScreen) {
            libraryWindowSize = window.frame.size
            Self.saveWindowSize(window.frame.size, forKey: Self.libraryWindowSizeKey)
            window.contentMinSize = Self.readerMinSize
        }
        withAnimation(.easeInOut(duration: 0.22)) {
            self.route = .reader
        }
        if let window, !window.styleMask.contains(.fullScreen), let targetSize = readerWindowSize {
            let visible = (window.screen ?? NSScreen.main)?.visibleFrame
                ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            let targetFrame = WindowTransitionMath.anchoredFrame(
                for: targetSize,
                from: window.frame,
                visibleFrame: visible,
                minSize: Self.readerMinSize
            )
            WindowTransitionAnimator.animate(window, to: targetFrame)
        }
    }

    private func transitionToLibrary(smartSavedFrame: CGRect?) {
        let window = hostWindow ?? readerVM.hostWindow
        var targetFrame: CGRect?
        if let window, !window.styleMask.contains(.fullScreen) {
            if smartSavedFrame == nil && readerVM.fitMode != .smart {
                readerWindowSize = window.frame.size
                Self.saveWindowSize(window.frame.size, forKey: Self.readerWindowSizeKey)
            }
            let visible = (window.screen ?? NSScreen.main)?.visibleFrame
                ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            if let saved = smartSavedFrame {
                targetFrame = WindowTransitionMath.anchoredFrame(
                    for: saved.size,
                    from: window.frame,
                    visibleFrame: visible,
                    minSize: Self.libraryMinSize
                )
            } else if let libSize = libraryWindowSize {
                targetFrame = WindowTransitionMath.anchoredFrame(
                    for: libSize,
                    from: window.frame,
                    visibleFrame: visible,
                    minSize: Self.libraryMinSize
                )
            }
        }
        withAnimation(.easeInOut(duration: 0.22)) {
            self.route = .library
        }
        if let window, !window.styleMask.contains(.fullScreen) {
            if let targetFrame, WindowTransitionMath.isSignificantlyDifferent(window.frame, targetFrame) {
                WindowTransitionAnimator.animate(window, to: targetFrame) { [weak self, weak window] in
                    guard self?.route == .library else { return }
                    window?.contentMinSize = Self.libraryMinSize
                }
            } else {
                window.contentMinSize = Self.libraryMinSize
            }
        }
    }

    private static func saveWindowSize(_ size: CGSize, forKey key: String) {
        guard size.width >= 320, size.height >= 320 else { return }
        UserDefaults.standard.set([Double(size.width), Double(size.height)], forKey: key)
    }

    private static func loadWindowSize(forKey key: String) -> CGSize? {
        guard let arr = UserDefaults.standard.array(forKey: key) as? [Double],
              arr.count == 2,
              arr[0] >= 320, arr[1] >= 320 else {
            return nil
        }
        return CGSize(width: arr[0], height: arr[1])
    }

    public func start() async {
        guard !isStarted else { return }
        appearance.applyToApp()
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
        libraryRefreshAfterTransitionTask?.cancel()
        libraryRefreshAfterTransitionTask = nil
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
