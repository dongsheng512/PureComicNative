import AppKit
import DaemonClient
import DesignSystem
import Enhance
import Library
import Reader
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var coordinator: AppCoordinator?
    private var bufferedURLs: [URL] = []
    private var isTerminating = false

    func application(_ application: NSApplication, open urls: [URL]) {
        if let coordinator {
            Task { @MainActor in
                await coordinator.handleOpenURLs(urls)
            }
        } else {
            bufferedURLs.append(contentsOf: urls)
        }
    }

    func flushBufferedURLsIfNeeded() {
        guard let coordinator, !bufferedURLs.isEmpty else { return }
        let urls = bufferedURLs
        bufferedURLs.removeAll()
        Task { @MainActor in
            await coordinator.handleExternalOpenURLsIfNeeded(urls)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isTerminating {
            return .terminateNow
        }
        let wholeBookJobs = coordinator?.activeWholeBookJobCount ?? 0
        let readerEnhancing = coordinator?.isReaderEnhancing ?? false
        let libraryImporting = coordinator?.isLibraryImporting ?? false
        let hasActiveWork = AppTerminationPolicy.shouldConfirmQuit(
            wholeBookJobs: wholeBookJobs,
            readerEnhancing: readerEnhancing,
            libraryImporting: libraryImporting
        )
        if hasActiveWork {
            var activeParts: [String] = []
            if wholeBookJobs > 0 { activeParts.append("\(wholeBookJobs) 个整本增强任务") }
            if readerEnhancing { activeParts.append("阅读器 AI 增强") }
            if libraryImporting { activeParts.append("书库批量导入") }

            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "仍有后台任务正在运行（\(activeParts.joined(separator: "、"))）"
            alert.informativeText = "关闭窗口不会中断后台任务。如果现在退出应用，将安全中止任务并尽量保存已完成进度。"
            alert.addButton(withTitle: "继续运行")
            alert.addButton(withTitle: "安全中止并退出")
            if alert.runModal() == .alertFirstButtonReturn {
                return .terminateCancel
            }
        }

        for window in NSApp.windows {
            window.orderOut(nil)
        }
        guard let coordinator else { return .terminateNow }
        isTerminating = true
        let grace = AppTerminationPolicy.shutdownGraceTimeout(hasActiveWork: hasActiveWork)
        Task { @MainActor in
            await coordinator.shutdown(graceTimeout: grace)
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !isTerminating else { return }
        for window in NSApp.windows {
            window.orderOut(nil)
        }
        guard let coordinator else { return }
        coordinator.prepareForTermination()
        let client = coordinator.client
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await client.stop(graceTimeout: 0.25)
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 0.35)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        AppTerminationPolicy.shouldTerminateAfterLastWindowClosed(
            wholeBookJobs: coordinator?.activeWholeBookJobCount ?? 0,
            readerEnhancing: coordinator?.isReaderEnhancing ?? false,
            libraryImporting: coordinator?.isLibraryImporting ?? false
        )
    }

    func applicationDidResignActive(_ notification: Notification) {
        MemoryPressureHelper.reclaimMallocPages()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            for window in NSApp.windows {
                window.makeKeyAndOrderFront(nil)
            }
        }
        return true
    }
}

private extension AppCoordinator {
    func handleExternalOpenURLsIfNeeded(_ urls: [URL]) async {
        await handleOpenURLs(urls)
    }
}

@main
struct PureComicApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var coordinator = AppCoordinator()

    var body: some Scene {
        WindowGroup("PureComic") {
            ZStack {
                switch coordinator.route {
                case .library:
                    MainWorkspaceView(coordinator: coordinator)
                        .transition(.opacity)
                        .zIndex(0)
                case .reader:
                    ReaderRootView(vm: coordinator.readerVM)
                        .transition(.opacity)
                        .zIndex(1)
                }
            }
            .preferredColorScheme(coordinator.appearance.colorScheme)
            .frame(minWidth: 480, minHeight: 420)
            .background(
                HostWindowObserver { window in
                    coordinator.attachHostWindow(window)
                }
            )
            .task {
                appDelegate.coordinator = coordinator
                appDelegate.flushBufferedURLsIfNeeded()
                await coordinator.start()
            }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("导入漫画...") {
                    Task { await coordinator.libraryVM.importFilesOrFolders() }
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("扫描目录...") {
                    Task { await coordinator.libraryVM.scanDirectory() }
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])

                if coordinator.route == .library {
                    Divider()

                    Button("搜索书库") {
                        coordinator.mainTab = .library
                        coordinator.isSearchExpanded = true
                    }
                    .keyboardShortcut("f", modifiers: .command)

                    Button("刷新书库") {
                        Task { await coordinator.libraryVM.loadLibrary() }
                    }
                    .keyboardShortcut("r", modifiers: .command)
                }
            }

            CommandGroup(after: .toolbar) {
                if coordinator.route == .library {
                    Button("网格视图") {
                        coordinator.libraryVM.viewMode = .grid
                    }
                    .keyboardShortcut("1", modifiers: .command)

                    Button("列表视图") {
                        coordinator.libraryVM.viewMode = .list
                    }
                    .keyboardShortcut("2", modifiers: .command)
                } else {
                    Button("单页模式") {
                        coordinator.readerVM.setReadingMode(.single)
                    }
                    .keyboardShortcut("1", modifiers: .command)

                    Button("双页模式") {
                        coordinator.readerVM.setReadingMode(.double)
                    }
                    .keyboardShortcut("2", modifiers: .command)

                    Button("竖读模式") {
                        coordinator.readerVM.setReadingMode(.webtoon)
                    }
                    .keyboardShortcut("3", modifiers: .command)

                    Divider()

                    Button("添加/移除书签") {
                        coordinator.readerVM.toggleBookmark()
                    }
                    .keyboardShortcut("d", modifiers: .command)

                    Button("导出当前页…") {
                        coordinator.readerVM.exportCurrentPage()
                    }
                    .keyboardShortcut("e", modifiers: .command)
                }
            }
        }

        Settings {
            NativeSettingsView(coordinator: coordinator)
        }
    }
}
