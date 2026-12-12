import AppKit
import DesignSystem
import Enhance
import Library
import Reader
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var coordinator: AppCoordinator?
    private var bufferedURLs: [URL] = []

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

    func applicationWillTerminate(_ notification: Notification) {
        for window in NSApp.windows {
            window.orderOut(nil)
        }
        guard let coordinator else { return }
        coordinator.prepareForTermination()
        let client = coordinator.client
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await client.stop()
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 0.35)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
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
            Group {
                switch coordinator.route {
                case .library:
                    MainWorkspaceView(coordinator: coordinator)
                case .reader:
                    ReaderRootView(vm: coordinator.readerVM)
                }
            }
            .preferredColorScheme(coordinator.appearance.colorScheme)
            .frame(minWidth: 960, minHeight: 640)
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

                Divider()

                Button("搜索书库") {
                    coordinator.route = .library
                    coordinator.mainTab = .library
                    coordinator.isSearchExpanded = true
                }
                .keyboardShortcut("f", modifiers: .command)

                Button("刷新书库") {
                    Task { await coordinator.libraryVM.loadLibrary() }
                }
                .keyboardShortcut("r", modifiers: .command)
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
                }
            }
        }

        Settings {
            NativeSettingsView(coordinator: coordinator)
        }
    }
}

private struct NativeSettingsView: View {
    @Bindable var coordinator: AppCoordinator
    @State private var workRootPath: String = ""
    @State private var migrationStatus: String?

    var body: some View {
        TabView {
            generalTab
                .tabItem {
                    Label("通用", systemImage: "gearshape")
                }

            watchFoldersTab
                .tabItem {
                    Label("监控目录", systemImage: "folder.badge.gearshape")
                }

            CacheManagerView(vm: coordinator.enhanceVM)
                .tabItem {
                    Label("缓存", systemImage: "internaldrive")
                }

            DiagnosticsView(
                vm: coordinator.enhanceVM,
                daemonPid: coordinator.daemonPid,
                restartCount: coordinator.restartCount,
                protocolVersion: coordinator.daemonProtocolVersion,
                protocolWarning: coordinator.protocolWarning
            )
            .tabItem {
                Label("诊断", systemImage: "stethoscope")
            }
        }
        .frame(width: 680, height: 480)
        .preferredColorScheme(coordinator.appearance.colorScheme)
        .task {
            workRootPath = await coordinator.client.resolvedWorkRootPath()
        }
    }

    private var generalTab: some View {
        Form {
            Section("外观") {
                Picker("应用主题", selection: $coordinator.appearance) {
                    ForEach(AppAppearance.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Picker(L10n.tr("settings.language", language: coordinator.language, fallback: "界面语言"), selection: $coordinator.language) {
                    ForEach(AppLanguage.allCases) { lang in
                        Text(lang.label).tag(lang)
                    }
                }
            }

            Section("阅读器") {
                Picker("页面显示方案", selection: Binding(
                    get: { coordinator.readerVM.displayStyle },
                    set: { coordinator.readerVM.displayStyle = $0 }
                )) {
                    ForEach(ReaderDisplayStyle.allCases) { style in
                        Text(style.label).tag(style)
                    }
                }
                .pickerStyle(.segmented)

                Text(coordinator.readerVM.displayStyle.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("数据与迁移") {
                LabeledContent("数据目录") {
                    Text(workRootPath.isEmpty ? "加载中..." : workRootPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                HStack {
                    Button("导入旧版阅读偏好 (JSON)…") {
                        importLegacyPrefs()
                    }
                    if let status = migrationStatus {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var watchFoldersTab: some View {
        Form {
            Section("自动监控目录") {
                if coordinator.libraryVM.watchFolders.isEmpty {
                    Text("暂无监控目录，添加后启动或刷新书库时会自动发现新漫画")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(coordinator.libraryVM.watchFolders, id: \.self) { folder in
                        HStack {
                            Image(systemName: "folder")
                                .foregroundStyle(.secondary)
                            Text(folder)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("移除", role: .destructive) {
                                coordinator.libraryVM.removeWatchFolder(folder)
                            }
                        }
                    }
                }

                HStack {
                    Button("添加目录...") {
                        Task { await coordinator.libraryVM.addWatchFolder() }
                    }
                    Button("立即同步") {
                        Task { await coordinator.libraryVM.syncWatchFolders() }
                    }
                    .disabled(coordinator.libraryVM.watchFolders.isEmpty)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func importLegacyPrefs() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "选择从旧版 PureComic 导出的阅读偏好 JSON 文件"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            let count = try ReaderPrefsStore.importLegacyPrefsJSON(data)
            migrationStatus = "已导入 \(count) 本阅读偏好"
        } catch {
            migrationStatus = "导入失败: \(error.localizedDescription)"
        }
    }
}
