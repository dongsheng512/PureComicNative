import DesignSystem
import Enhance
import Library
import SwiftUI

struct MainWorkspaceView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var coordinator: AppCoordinator
    @Namespace private var tabNamespace
    @FocusState private var searchFocused: Bool

    @State private var showFilterPopover = false
    @State private var showImportPopover = false
    @State private var showMorePopover = false
    @State private var isFullScreen = false

    var body: some View {
        ZStack(alignment: .top) {
            Group {
                switch coordinator.mainTab {
                case .library:
                    LibraryShelfView(vm: coordinator.libraryVM, topBarInset: 68)
                case .enhance:
                    EnhanceStudioView(vm: coordinator.enhanceVM, topBarInset: 68)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea(.container, edges: .top)

            floatingGlassTopBar
        }
        .overlay(alignment: .bottom) {
            enhanceToastOverlay
        }
        .animation(
            .spring(response: 0.28, dampingFraction: 0.86),
            value: enhanceToastToken
        )
        .task(id: coordinator.enhanceVM.bannerMessage) {
            guard let msg = coordinator.enhanceVM.bannerMessage else { return }
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            if coordinator.enhanceVM.bannerMessage == msg {
                withAnimation(.easeOut(duration: 0.2)) {
                    coordinator.enhanceVM.bannerMessage = nil
                }
            }
        }
        .task(id: coordinator.enhanceVM.errorMessage) {
            guard let err = coordinator.enhanceVM.errorMessage else { return }
            try? await Task.sleep(for: .seconds(6.0))
            guard !Task.isCancelled else { return }
            if coordinator.enhanceVM.errorMessage == err {
                withAnimation(.easeOut(duration: 0.2)) {
                    coordinator.enhanceVM.errorMessage = nil
                }
            }
        }
        .background(
            WindowChromeConfigurator(hideTrafficLights: false, barHeight: 52) { fullScreen in
                withAnimation(.easeInOut(duration: 0.2)) {
                    isFullScreen = fullScreen
                }
            }
        )
        .onChange(of: coordinator.isSearchExpanded) { _, expanded in
            if expanded {
                searchFocused = true
            }
        }
    }

    private var enhanceToastToken: String? {
        if let err = coordinator.enhanceVM.errorMessage {
            return "err:\(err)"
        }
        if let msg = coordinator.enhanceVM.bannerMessage {
            return "msg:\(msg)"
        }
        return nil
    }

    private var hasLibraryToastVisible: Bool {
        coordinator.mainTab == .library && (
            coordinator.libraryVM.errorMessage != nil || coordinator.libraryVM.bannerMessage != nil
        )
    }

    @ViewBuilder
    private var enhanceToastOverlay: some View {
        let bottomPadding: CGFloat = hasLibraryToastVisible ? 70 : 22
        if let err = coordinator.enhanceVM.errorMessage {
            toastCapsule(
                icon: "exclamationmark.triangle.fill",
                iconColor: .red,
                tint: Color.red.opacity(0.22),
                message: err,
                lineLimit: 2
            ) {
                withAnimation(.easeOut(duration: 0.18)) {
                    coordinator.enhanceVM.errorMessage = nil
                }
            }
            .padding(.bottom, bottomPadding)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let msg = coordinator.enhanceVM.bannerMessage {
            toastCapsule(
                icon: "checkmark.circle.fill",
                iconColor: .green,
                tint: Color.green.opacity(0.18),
                message: msg,
                lineLimit: 1
            ) {
                withAnimation(.easeOut(duration: 0.18)) {
                    coordinator.enhanceVM.bannerMessage = nil
                }
            }
            .padding(.bottom, bottomPadding)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func toastCapsule(
        icon: String,
        iconColor: Color,
        tint: Color,
        message: String,
        lineLimit: Int,
        onDismiss: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(iconColor)
            Text(message)
                .font(.callout.weight(.medium))
                .lineLimit(lineLimit)
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("关闭提示")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .adaptiveGlassCapsule(interactive: true, tint: tint)
        .shadow(color: .black.opacity(0.16), radius: 12, y: 4)
    }

    private var floatingGlassTopBar: some View {
        ZStack {
            WindowDragArea()
                .frame(height: 52)

            AdaptiveGlassContainer(spacing: 12) {
                ZStack {
                    // Center-pinned Liquid Glass tab switcher
                    centerTabSwitcher

                    // Leading & Trailing aligned Liquid Glass pills
                    HStack(spacing: 12) {
                        if !isFullScreen {
                            Color.clear
                                .frame(width: WindowChromeConfigurator.trafficLightSpacerWidth, height: 1)
                        }

                        if coordinator.mainTab == .library {
                            leadingFilterPill
                        }

                        Spacer()

                        trailingActionCluster
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
        .frame(height: 52)
        .ignoresSafeArea(.container, edges: .top)
    }

    // MARK: - Leading Filter / Back Pill (34pt)

    @ViewBuilder
    private var leadingFilterPill: some View {
        if coordinator.libraryVM.openedCollectionId != nil {
            Button {
                coordinator.libraryVM.openedCollectionId = nil
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                    Text("返回书架")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .padding(.horizontal, 12)
                .frame(height: 34)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .adaptiveGlassCapsule(interactive: true)
        } else {
            let filter = coordinator.libraryVM.filter
            let activeTag = coordinator.libraryVM.selectedTag?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasActiveTag = activeTag?.isEmpty == false
            let count = hasActiveTag
                ? coordinator.libraryVM.shelfItems.count
                : coordinator.libraryVM.count(for: filter)
            let pillLabel: String = {
                if let tag = activeTag, !tag.isEmpty {
                    return filter == .all ? "#\(tag)" : "\(filter.label) · #\(tag)"
                }
                return filter == .all ? "全部漫画" : filter.label
            }()
            Button {
                showFilterPopover.toggle()
            } label: {
                HStack(spacing: 6) {
                    Text(pillLabel)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    if count > 0 {
                        Text("\(count)")
                            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 13)
                .frame(height: 34)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .adaptiveGlassCapsule(interactive: true)
            .popover(isPresented: $showFilterPopover, arrowEdge: .bottom) {
                filterPopoverContent
            }
        }
    }

    private var filterPopoverContent: some View {
        let vm = coordinator.libraryVM
        let tags = vm.readingStats.allTags
        let filters = LibraryFilter.allCases.filter { f in
            if f == .missing {
                return vm.count(for: .missing) > 0 || vm.filter == .missing
            }
            return true
        }
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(filters) { f in
                let active = vm.filter == f
                let cnt = vm.count(for: f)
                Button {
                    vm.filter = f
                    showFilterPopover = false
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .opacity(active ? 1 : 0)
                            .foregroundStyle(Color.accentColor)
                        Text(f == .all ? "全部漫画" : f.label)
                            .font(.callout)
                        Spacer()
                        Text("\(cnt)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(active ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                    .hoverHighlight(cornerRadius: 6)
                }
                .buttonStyle(.plain)
            }

            if !tags.isEmpty {
                Divider()
                    .padding(.vertical, 4)

                HStack {
                    Text("按标签筛选")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if vm.selectedTag != nil {
                        Button("清除") {
                            vm.selectedTag = nil
                            showFilterPopover = false
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 2)

                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(tags) { item in
                            let active = vm.selectedTag?.caseInsensitiveCompare(item.tag) == .orderedSame
                            Button {
                                vm.selectedTag = active ? nil : item.tag
                                showFilterPopover = false
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .semibold))
                                        .opacity(active ? 1 : 0)
                                        .foregroundStyle(Color.accentColor)
                                    Text("#\(item.tag)")
                                        .font(.callout)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer()
                                    Text("\(item.count)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(active ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                                .hoverHighlight(cornerRadius: 6)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 180)
            }
        }
        .padding(8)
        .frame(width: 210)
    }

    // MARK: - Center Tab Switcher (34pt)

    private var centerTabSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(MainTab.allCases) { tab in
                let isSelected = coordinator.mainTab == tab
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                        coordinator.mainTab = tab
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab == .library ? "books.vertical" : "wand.and.stars")
                            .font(.system(size: 12, weight: .medium))
                        Text(tab.label)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 28)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(Color.primary.opacity(0.11))
                                .matchedGeometryEffect(id: "mainTabPill", in: tabNamespace)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .frame(height: 34)
        .adaptiveGlassCapsule(interactive: true)
    }

    // MARK: - Trailing Unified Liquid Glass Pill (34pt)

    @ViewBuilder
    private var trailingActionCluster: some View {
        let searchExpanded = coordinator.mainTab == .library && (coordinator.isSearchExpanded || !coordinator.libraryVM.searchQuery.isEmpty)

        if searchExpanded {
            searchGlassField
        } else {
            HStack(spacing: 2) {
                if coordinator.mainTab == .library {
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                            coordinator.isSearchExpanded = true
                        }
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 13.5, weight: .medium))
                            .frame(width: 30, height: 28)
                            .contentShape(Capsule())
                            .hoverCapsuleHighlight()
                    }
                    .buttonStyle(.plain)
                    .help("搜索书库 (⌘F)")

                    Button {
                        showImportPopover.toggle()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 14, weight: .medium))
                            .frame(width: 30, height: 28)
                            .contentShape(Capsule())
                            .hoverCapsuleHighlight()
                    }
                    .buttonStyle(.plain)
                    .help("导入或扫描漫画")
                    .popover(isPresented: $showImportPopover, arrowEdge: .bottom) {
                        importPopoverContent
                    }
                }

                jobsToolbarButton

                appearanceToolbarButton

                Button {
                    showMorePopover.toggle()
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13.5, weight: .medium))
                        .frame(width: 30, height: 28)
                        .contentShape(Capsule())
                        .hoverCapsuleHighlight()
                }
                .buttonStyle(.plain)
                .help("更多选项与设置")
                .popover(isPresented: $showMorePopover, arrowEdge: .bottom) {
                    morePopoverContent
                }
            }
            .padding(.horizontal, 5)
            .frame(height: 34)
            .adaptiveGlassCapsule(interactive: true)
        }
    }

    private var searchGlassField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)

            TextField(
                "搜索书名或路径",
                text: Binding(
                    get: { coordinator.libraryVM.searchQuery },
                    set: { coordinator.libraryVM.searchQuery = $0 }
                )
            )
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
            .focused($searchFocused)
            .onExitCommand {
                coordinator.libraryVM.searchQuery = ""
                withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                    coordinator.isSearchExpanded = false
                }
            }

            Button {
                coordinator.libraryVM.searchQuery = ""
                searchFocused = false
                withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                    coordinator.isSearchExpanded = false
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .frame(width: 220, height: 34)
        .adaptiveGlassCapsule(interactive: true)
        .transition(.scale(scale: 0.92, anchor: .trailing).combined(with: .opacity))
    }

    private var jobsToolbarButton: some View {
        let active = coordinator.enhanceVM.activeJobCount
        return Button {
            coordinator.showJobsPopover.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: active > 0 ? "arrow.triangle.2.circlepath" : "tray")
                    .font(.system(size: 13.5, weight: .medium))
                if active > 0 {
                    Text("\(active)")
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                }
            }
            .foregroundStyle(active > 0 ? Color.accentColor : Color.primary)
            .padding(.horizontal, active > 0 ? 8 : 0)
            .frame(minWidth: 30)
            .frame(height: 28)
            .contentShape(Capsule())
            .hoverCapsuleHighlight()
        }
        .buttonStyle(.plain)
        .help("任务队列")
        .popover(isPresented: $coordinator.showJobsPopover, arrowEdge: .bottom) {
            JobQueuePopoverView(vm: coordinator.enhanceVM)
        }
    }

    private var appearanceToolbarButton: some View {
        Button {
            coordinator.appearance = coordinator.appearance.toggled(effectiveScheme: colorScheme)
        } label: {
            Image(systemName: coordinator.appearance.symbolName)
                .font(.system(size: 13.5, weight: .medium))
                .frame(width: 30, height: 28)
                .contentShape(Capsule())
                .hoverCapsuleHighlight()
        }
        .buttonStyle(.plain)
        .help("切换应用主题（当前：\(coordinator.appearance.label)，右键可选跟随系统）")
        .contextMenu {
            ForEach(AppAppearance.allCases) { mode in
                Button {
                    coordinator.appearance = mode
                } label: {
                    if coordinator.appearance == mode {
                        Label(mode.label, systemImage: "checkmark")
                    } else {
                        Text(mode.label)
                    }
                }
            }
        }
    }

    private var importPopoverContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button {
                showImportPopover = false
                Task { await coordinator.libraryVM.importFilesOrFolders() }
            } label: {
                HStack {
                    Label("导入文件或文件夹…", systemImage: "doc.badge.plus")
                    Spacer()
                    Text("⌘O")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .hoverHighlight(cornerRadius: 6)
            }
            .buttonStyle(.plain)

            Button {
                showImportPopover = false
                Task { await coordinator.libraryVM.scanDirectory() }
            } label: {
                HStack {
                    Label("扫描目录…", systemImage: "folder.badge.plus")
                    Spacer()
                    Text("⇧⌘O")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .hoverHighlight(cornerRadius: 6)
            }
            .buttonStyle(.plain)
        }
        .padding(8)
        .frame(width: 230)
    }

    private var morePopoverContent: some View {
        let vm = coordinator.libraryVM
        return VStack(alignment: .leading, spacing: 4) {
            if coordinator.mainTab == .library {
                Text("视图")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.top, 2)

                Picker("视图", selection: Binding(
                    get: { vm.viewMode },
                    set: { vm.viewMode = $0 }
                )) {
                    Label("网格", systemImage: "square.grid.2x2").tag(LibraryViewMode.grid)
                    Label("列表", systemImage: "list.bullet").tag(LibraryViewMode.list)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .padding(.horizontal, 8)
                .padding(.bottom, 4)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("封面大小")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if abs(vm.gridCardWidth - LibraryPrefsStore.defaultGridCardWidth) > 0.5 {
                            Button {
                                vm.gridCardWidth = LibraryPrefsStore.defaultGridCardWidth
                            } label: {
                                Image(systemName: "arrow.counterclockwise")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("重置为默认大小 (\(Int(LibraryPrefsStore.defaultGridCardWidth)) pt)")
                        }
                        Text("\(Int(vm.gridCardWidth.rounded())) pt")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Slider(
                        value: Binding(
                            get: { Double(vm.gridCardWidth) },
                            set: { vm.gridCardWidth = CGFloat($0) }
                        ),
                        in: Double(LibraryPrefsStore.minGridCardWidth)...Double(LibraryPrefsStore.maxGridCardWidth),
                        step: 8
                    )
                    .controlSize(.small)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 4)

                Divider()

                Text("排序方式")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.top, 2)

                ForEach(LibrarySort.allCases) { s in
                    let active = vm.sort == s
                    Button {
                        vm.sort = s
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                                .opacity(active ? 1 : 0)
                                .foregroundStyle(Color.accentColor)
                            Text(s.label)
                                .font(.callout)
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(active ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                        .hoverHighlight(cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                }

                Divider()

                Button {
                    showMorePopover = false
                    vm.isSelectionMode.toggle()
                    if !vm.isSelectionMode {
                        vm.selectedEntryIds.removeAll()
                        vm.lastSelectedEntryId = nil
                    }
                } label: {
                    HStack {
                        Label(vm.isSelectionMode ? "退出多选" : "多选创建合集", systemImage: "checklist")
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                    .hoverHighlight(cornerRadius: 6)
                }
                .buttonStyle(.plain)

                Button {
                    showMorePopover = false
                    vm.showSmartOrganizeSheet = true
                } label: {
                    HStack {
                        Label("智能整理合集…", systemImage: "sparkles.rectangle.stack")
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                    .hoverHighlight(cornerRadius: 6)
                }
                .buttonStyle(.plain)

                Button {
                    showMorePopover = false
                    vm.showStatsSheet = true
                } label: {
                    HStack {
                        Label("阅读统计…", systemImage: "chart.bar.xaxis")
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                    .hoverHighlight(cornerRadius: 6)
                }
                .buttonStyle(.plain)

                Divider()
            }

            SettingsLink {
                HStack {
                    Label("设置…", systemImage: "gearshape")
                    Spacer()
                    Text("⌘,")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .hoverHighlight(cornerRadius: 6)
            }
            .buttonStyle(.plain)
        }
        .padding(8)
        .frame(width: 220)
    }
}
