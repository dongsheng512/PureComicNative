import AppKit
import DaemonClient
import DesignSystem
import Enhance
import Library
import Reader
import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
    case general
    case readingAndAI
    case watchFolders
    case storage
    case diagnostics

    var id: String { rawValue }

    var label: String {
        switch self {
        case .general: return "通用"
        case .readingAndAI: return "阅读与 AI"
        case .watchFolders: return "扫描目录"
        case .storage: return "存储与缓存"
        case .diagnostics: return "诊断与关于"
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape.fill"
        case .readingAndAI: return "book.pages.fill"
        case .watchFolders: return "folder.fill.badge.gearshape"
        case .storage: return "internaldrive.fill"
        case .diagnostics: return "stethoscope"
        }
    }

    var tint: Color {
        switch self {
        case .general: return .gray
        case .readingAndAI: return .blue
        case .watchFolders: return .orange
        case .storage: return .teal
        case .diagnostics: return .green
        }
    }
}

struct NativeSettingsView: View {
    @Bindable var coordinator: AppCoordinator
    @State private var selection: SettingsSection = .general
    @State private var workRootPath: String = ""
    @State private var migrationStatus: String?
    @State private var showLegacyMigration = false
    @State private var copiedWorkRoot = false

    private var appVersionText: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 192)
                .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            detailContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 760, height: 540)
        .preferredColorScheme(coordinator.appearance.colorScheme)
        .task {
            workRootPath = await coordinator.client.resolvedWorkRootPath()
            if coordinator.enhanceVM.engines.isEmpty {
                await coordinator.enhanceVM.loadInitialStudioData()
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "books.vertical.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28, height: 28)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text("PureComic")
                        .font(.callout.weight(.semibold))
                    Text("v\(appVersionText)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 14)
            .padding(.bottom, 12)

            ForEach(SettingsSection.allCases) { section in
                let active = selection == section
                Button {
                    selection = section
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: section.icon)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 22, height: 22)
                            .background(section.tint.gradient, in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                        Text(section.label)
                            .font(.callout.weight(active ? .semibold : .regular))
                            .foregroundStyle(active ? Color.accentColor : Color.primary)

                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        active ? Color.accentColor.opacity(0.12) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 8)
            }

            Spacer()
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        switch selection {
        case .general:
            generalSection
        case .readingAndAI:
            readingAndAISection
        case .watchFolders:
            watchFoldersSection
        case .storage:
            CacheManagerView(vm: coordinator.enhanceVM)
        case .diagnostics:
            DiagnosticsView(
                vm: coordinator.enhanceVM,
                daemonPid: coordinator.daemonPid,
                restartCount: coordinator.restartCount,
                protocolVersion: coordinator.daemonProtocolVersion,
                protocolWarning: coordinator.protocolWarning
            )
        }
    }

    // MARK: - General

    private var generalSection: some View {
        Form {
            Section("外观") {
                Picker("应用主题", selection: $coordinator.appearance) {
                    ForEach(AppAppearance.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section("书库默认") {
                Picker("默认视图", selection: Binding(
                    get: { coordinator.libraryVM.viewMode },
                    set: { coordinator.libraryVM.viewMode = $0 }
                )) {
                    Label("网格", systemImage: "square.grid.2x2").tag(LibraryViewMode.grid)
                    Label("列表", systemImage: "list.bullet").tag(LibraryViewMode.list)
                }
                .pickerStyle(.segmented)

                Picker("默认排序", selection: Binding(
                    get: { coordinator.libraryVM.sort },
                    set: { coordinator.libraryVM.sort = $0 }
                )) {
                    ForEach(LibrarySort.allCases) { sort in
                        Text(sort.label).tag(sort)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("封面大小")
                        Spacer()
                        Text("\(Int(coordinator.libraryVM.gridCardWidth.rounded())) pt")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if Int(coordinator.libraryVM.gridCardWidth.rounded()) != Int(LibraryPrefsStore.defaultGridCardWidth) {
                            Button("恢复默认") {
                                coordinator.libraryVM.gridCardWidth = LibraryPrefsStore.defaultGridCardWidth
                            }
                            .buttonStyle(.borderless)
                            .font(.caption)
                        }
                    }
                    Slider(
                        value: Binding(
                            get: { Double(coordinator.libraryVM.gridCardWidth) },
                            set: { coordinator.libraryVM.gridCardWidth = CGFloat($0) }
                        ),
                        in: Double(LibraryPrefsStore.minGridCardWidth)...Double(LibraryPrefsStore.maxGridCardWidth),
                        step: 8
                    )
                }
            }

            Section("数据目录") {
                HStack(spacing: 8) {
                    Text(workRootPath.isEmpty ? "加载中..." : workRootPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("复制") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(workRootPath, forType: .string)
                        copiedWorkRoot = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copiedWorkRoot = false
                        }
                    }
                    .controlSize(.small)
                    .disabled(workRootPath.isEmpty)

                    Button("打开") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: workRootPath))
                    }
                    .controlSize(.small)
                    .disabled(workRootPath.isEmpty)
                }
                if copiedWorkRoot {
                    Text("已复制路径到剪贴板")
                        .font(.caption2)
                        .foregroundStyle(.green)
                }
            }

            Section {
                DisclosureGroup("高级与旧版迁移", isExpanded: $showLegacyMigration) {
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
                    .padding(.top, 6)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Reading & AI

    private var readingAndAISection: some View {
        let profiles = EngineCatalog.profiles(from: coordinator.enhanceVM.engines)
        let currentProfile = EngineCatalog.profile(
            id: coordinator.readerVM.selectedEngineId,
            in: coordinator.enhanceVM.engines
        )

        return Form {
            Section("阅读器外观") {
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

                LabeledContent("默认画布背景") {
                    HStack(spacing: 10) {
                        ForEach(ReaderBgId.allCases) { bg in
                            let selected = coordinator.readerVM.bgPreset == bg
                            Button {
                                coordinator.readerVM.bgPreset = bg
                            } label: {
                                VStack(spacing: 3) {
                                    Circle()
                                        .fill(bg.swiftUIColor)
                                        .frame(width: 24, height: 24)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(
                                                    selected ? Color.accentColor : Color.primary.opacity(0.22),
                                                    lineWidth: selected ? 2.5 : 1
                                                )
                                        )
                                    Text(bg.label)
                                        .font(.caption2)
                                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("竖读默认宽度")
                        Spacer()
                        Text("\(Int(coordinator.readerVM.webtoonMaxWidth)) px")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if Int(coordinator.readerVM.webtoonMaxWidth) != 860 {
                            Button("恢复默认") {
                                coordinator.readerVM.webtoonMaxWidth = 860
                            }
                            .buttonStyle(.borderless)
                            .font(.caption)
                        }
                    }
                    Slider(
                        value: Binding(
                            get: { Double(coordinator.readerVM.webtoonMaxWidth) },
                            set: { coordinator.readerVM.webtoonMaxWidth = CGFloat($0) }
                        ),
                        in: 480...1400,
                        step: 20
                    )
                }

                Picker("翻页键位方案", selection: Binding(
                    get: { coordinator.readerVM.keyPreset },
                    set: { coordinator.readerVM.keyPreset = $0 }
                )) {
                    ForEach(ReaderKeyPreset.allCases) { preset in
                        Text(preset.label).tag(preset)
                    }
                }
                .pickerStyle(.segmented)

                Text(coordinator.readerVM.keyPreset.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("AI 实时超分默认") {
                Toggle("打开漫画时默认开启实时超分", isOn: Binding(
                    get: { coordinator.readerVM.aiEnhanceOn },
                    set: { coordinator.readerVM.aiEnhanceOn = $0 }
                ))

                Picker("默认超分引擎", selection: Binding(
                    get: { currentProfile.id },
                    set: { newId in
                        let next = EngineCatalog.profile(id: newId, in: coordinator.enhanceVM.engines)
                        coordinator.readerVM.selectedEngineId = next.id
                        coordinator.readerVM.enhanceScale = Int(next.clampedScale(UInt8(clamping: coordinator.readerVM.enhanceScale)))
                    }
                )) {
                    ForEach(profiles) { eng in
                        Text("\(eng.displayName)（\(eng.sceneTag) · \(eng.scalesLabel)）")
                            .tag(eng.id)
                    }
                }

                if currentProfile.scales.count > 1 {
                    Picker("默认放大倍率", selection: Binding(
                        get: { Int(currentProfile.clampedScale(UInt8(clamping: coordinator.readerVM.enhanceScale))) },
                        set: { coordinator.readerVM.enhanceScale = $0 }
                    )) {
                        ForEach(currentProfile.scales, id: \.self) { s in
                            Text("\(s)×").tag(Int(s))
                        }
                    }
                    .pickerStyle(.segmented)
                } else {
                    LabeledContent("默认放大倍率") {
                        Text("模型原生 \(currentProfile.defaultScale)×")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                if currentProfile.id == "apisr-coreml"
                    && Int(currentProfile.clampedScale(UInt8(clamping: coordinator.readerVM.enhanceScale))) == 2 {
                    Toggle("APISR 2× 黑白页自动护网点 (MangaJaNai)", isOn: Binding(
                        get: { coordinator.readerVM.hybridBwRouting },
                        set: { coordinator.readerVM.hybridBwRouting = $0 }
                    ))
                }

                Text("单本书内单独修改的模型会按书记住，新打开的漫画使用以上默认配置。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Watch Folders

    private var watchFoldersSection: some View {
        Form {
            Section("自动扫描目录") {
                if coordinator.libraryVM.watchFolders.isEmpty {
                    ContentUnavailableView(
                        "暂无扫描目录",
                        systemImage: "folder.badge.gearshape",
                        description: Text("添加目录后，启动或点击立即同步时会自动发现新漫画")
                    )
                    .frame(maxWidth: .infinity, minHeight: 160)
                } else {
                    ForEach(coordinator.libraryVM.watchFolders, id: \.self) { folder in
                        let exists = FileManager.default.fileExists(atPath: folder)
                        HStack(spacing: 8) {
                            Image(systemName: exists ? "folder.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(exists ? Color.accentColor : Color.red)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(folder)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if !exists {
                                    Text("目录不存在或已移动")
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                }
                            }
                            Spacer()
                            if exists {
                                Button("打开") {
                                    NSWorkspace.shared.open(URL(fileURLWithPath: folder))
                                }
                                .controlSize(.small)
                            }
                            Button("移除", role: .destructive) {
                                coordinator.libraryVM.removeWatchFolder(folder)
                            }
                            .controlSize(.small)
                        }
                    }
                }

                HStack(spacing: 10) {
                    Button("添加目录…") {
                        Task { await coordinator.libraryVM.addWatchFolder() }
                    }

                    Button {
                        Task { await coordinator.libraryVM.syncWatchFolders() }
                    } label: {
                        HStack(spacing: 5) {
                            if coordinator.libraryVM.isSyncingWatchFolders {
                                ProgressView().controlSize(.small)
                            }
                            Text(coordinator.libraryVM.isSyncingWatchFolders ? "同步中…" : "立即同步")
                        }
                    }
                    .disabled(coordinator.libraryVM.watchFolders.isEmpty || coordinator.libraryVM.isSyncingWatchFolders)

                    Spacer()

                    if let summary = coordinator.libraryVM.lastWatchSyncSummary {
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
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
