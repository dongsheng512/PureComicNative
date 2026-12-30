import DaemonClient
import DesignSystem
import SwiftUI

struct ScanPreviewSheet: View {
    let preview: LibraryScanPreview
    let onConfirm: ([String], String?) -> Void
    let onCancel: () -> Void

    @State private var selectedPaths: Set<String>
    @State private var createCollectionAfterImport = false
    @State private var collectionTitle: String

    init(
        preview: LibraryScanPreview,
        onConfirm: @escaping ([String], String?) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.preview = preview
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        let initial = preview.candidates.filter { !$0.alreadyInLibrary }.map(\.path)
        _selectedPaths = State(initialValue: Set(initial))
        let folderName = URL(fileURLWithPath: preview.root).lastPathComponent
        _collectionTitle = State(initialValue: folderName)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("扫描结果预览")
                        .font(.headline)
                    Text(preview.root)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if preview.truncated {
                    Text("结果已截断")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .padding()

            Divider()

            List(preview.candidates) { cand in
                Toggle(isOn: Binding(
                    get: { selectedPaths.contains(cand.path) },
                    set: { checked in
                        if checked {
                            selectedPaths.insert(cand.path)
                        } else {
                            selectedPaths.remove(cand.path)
                        }
                    }
                )) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(cand.title)
                                .font(.body)
                            Text(cand.path)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Text(cand.kind.uppercased())
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if cand.alreadyInLibrary {
                            Text("已在书库")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.15), in: Capsule())
                        }
                    }
                }
            }

            Divider()

            VStack(spacing: 10) {
                if selectedPaths.count >= 2 {
                    HStack(spacing: 8) {
                        Toggle("导入后整理为合集", isOn: $createCollectionAfterImport)
                            .toggleStyle(.checkbox)
                            .font(.callout)
                        if createCollectionAfterImport {
                            TextField("合集名称", text: $collectionTitle)
                                .textFieldStyle(.roundedBorder)
                        }
                        Spacer()
                    }
                }

                HStack {
                    Button("全选未入库") {
                        selectedPaths = Set(preview.candidates.filter { !$0.alreadyInLibrary }.map(\.path))
                    }
                    Button("取消全选") {
                        selectedPaths.removeAll()
                    }
                    Spacer()
                    Button("取消", action: onCancel)
                    Button("导入选中 (\(selectedPaths.count))") {
                        let title: String? = (createCollectionAfterImport && selectedPaths.count >= 2)
                            ? collectionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                            : nil
                        onConfirm(Array(selectedPaths), title?.isEmpty == false ? title : nil)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedPaths.isEmpty)
                }
            }
            .padding()
        }
        .frame(width: 620, height: 490)
    }
}

struct WatchFoldersSheet: View {
    @Bindable var vm: LibraryViewModel
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("扫描目录")
                    .font(.headline)
                Spacer()
                Button("添加目录...") {
                    Task { await vm.addWatchFolder() }
                }
                Button("立即同步") {
                    Task { await vm.syncWatchFolders() }
                }
                .disabled(vm.watchFolders.isEmpty || vm.isSyncingWatchFolders)
            }
            .padding()

            Divider()

            if vm.watchFolders.isEmpty {
                ContentUnavailableView(
                    "暂无扫描目录",
                    systemImage: "folder.badge.gearshape",
                    description: Text("添加目录后，启动或刷新书库时会自动发现并导入新漫画")
                )
            } else {
                List {
                    ForEach(vm.watchFolders, id: \.self) { folder in
                        HStack {
                            Image(systemName: "folder")
                            Text(folder)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button(role: .destructive) {
                                vm.removeWatchFolder(folder)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }

            Divider()

            HStack {
                Spacer()
                Button("完成", action: onClose)
                    .buttonStyle(.borderedProminent)
            }
            .padding()
        }
        .frame(width: 520, height: 340)
    }
}

struct CollectionNameSheet: View {
    let mode: CollectionNameDialogMode
    let onSubmit: (String, [String], String?) -> Void
    let onCancel: () -> Void

    @State private var title: String
    @State private var orderedEntries: [LibraryEntry]
    @State private var selectedCoverId: String?
    @FocusState private var isTitleFocused: Bool

    init(
        mode: CollectionNameDialogMode,
        entries: [LibraryEntry],
        onSubmit: @escaping (String, [String], String?) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.mode = mode
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        let sorted = CollectionSmartHelper.naturalSort(entries)
        _orderedEntries = State(initialValue: sorted)
        switch mode {
        case .create:
            let suggested = CollectionSmartHelper.suggestCollectionTitle(for: sorted)
            _title = State(initialValue: suggested)
            _selectedCoverId = State(initialValue: sorted.first?.id)
        case .rename(_, let current):
            _title = State(initialValue: current)
            _selectedCoverId = State(initialValue: nil)
        }
    }

    private var isCreateMode: Bool {
        if case .create = mode { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(modeTitle)
                .font(.headline)

            TextField("合集名称", text: $title)
                .textFieldStyle(.roundedBorder)
                .focused($isTitleFocused)
                .onSubmit {
                    submitIfValid()
                }

            if isCreateMode {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("包含卷目（默认已按卷号排序）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if orderedEntries.count >= 2 {
                            Button("按卷号排序") {
                                orderedEntries = CollectionSmartHelper.naturalSort(orderedEntries)
                            }
                            .buttonStyle(.borderless)
                            .font(.caption)

                            Button("反转顺序") {
                                orderedEntries.reverse()
                            }
                            .buttonStyle(.borderless)
                            .font(.caption)
                        }
                    }

                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(Array(orderedEntries.enumerated()), id: \.element.id) { idx, entry in
                                let isCover = (selectedCoverId ?? orderedEntries.first?.id) == entry.id
                                HStack(spacing: 8) {
                                    Text("\(idx + 1)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 20, alignment: .trailing)

                                    Text(entry.title)
                                        .font(.callout)
                                        .lineLimit(1)
                                        .truncationMode(.middle)

                                    Spacer()

                                    Button {
                                        selectedCoverId = entry.id
                                    } label: {
                                        Image(systemName: isCover ? "star.fill" : "star")
                                            .font(.caption)
                                            .foregroundStyle(isCover ? Color.accentColor : Color.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help(isCover ? "当前合集封面" : "设为合集封面")

                                    if orderedEntries.count > 1 {
                                        Button {
                                            removeCandidate(entry.id)
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                        .help("移出本次创建列表")
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    isCover ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.03),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                }
            }

            HStack {
                if isCreateMode {
                    Text("点击星标可预设合集封面")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(isCreateMode ? "创建合集" : "确定") {
                    submitIfValid()
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || (isCreateMode && orderedEntries.isEmpty)
                )
            }
        }
        .padding()
        .frame(width: isCreateMode ? 440 : 340)
        .onAppear {
            DispatchQueue.main.async {
                isTitleFocused = true
            }
        }
    }

    private var modeTitle: String {
        switch mode {
        case .create:
            return "新建合集（\(orderedEntries.count) 本）"
        case .rename:
            return "重命名合集"
        }
    }

    private func removeCandidate(_ id: String) {
        orderedEntries.removeAll { $0.id == id }
        if selectedCoverId == id {
            selectedCoverId = orderedEntries.first?.id
        }
    }

    private func submitIfValid() {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isCreateMode {
            guard !orderedEntries.isEmpty else { return }
            let coverId = selectedCoverId.flatMap { id in
                orderedEntries.contains(where: { $0.id == id }) ? id : nil
            }
            onSubmit(trimmed, orderedEntries.map(\.id), coverId)
        } else {
            onSubmit(trimmed, [], nil)
        }
    }
}

struct SmartCollectionSuggestionsSheet: View {
    let suggestions: [SeriesSuggestion]
    let onCreate: ([(title: String, entryIds: [String])]) -> Void
    let onCancel: () -> Void

    @State private var selectedIds: Set<String>
    @State private var editedTitles: [String: String]

    init(
        suggestions: [SeriesSuggestion],
        onCreate: @escaping ([(title: String, entryIds: [String])]) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.suggestions = suggestions
        self.onCreate = onCreate
        self.onCancel = onCancel
        _selectedIds = State(initialValue: Set(suggestions.map(\.id)))
        var titles: [String: String] = [:]
        for item in suggestions {
            titles[item.id] = item.suggestedTitle
        }
        _editedTitles = State(initialValue: titles)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("智能整理合集")
                        .font(.headline)
                    Text("自动识别书库中尚未归档的同系列散本，按卷号排序创建")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding()

            Divider()

            if suggestions.isEmpty {
                ContentUnavailableView(
                    "暂无可合并系列",
                    systemImage: "sparkles.rectangle.stack",
                    description: Text("当前散本中没有检测到明显的同名系列多卷漫画")
                )
            } else {
                List(suggestions) { group in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Toggle(
                                "",
                                isOn: Binding(
                                    get: { selectedIds.contains(group.id) },
                                    set: { checked in
                                        if checked {
                                            selectedIds.insert(group.id)
                                        } else {
                                            selectedIds.remove(group.id)
                                        }
                                    }
                                )
                            )
                            .labelsHidden()
                            .toggleStyle(.checkbox)

                            TextField(
                                "合集名称",
                                text: Binding(
                                    get: { editedTitles[group.id] ?? group.suggestedTitle },
                                    set: { editedTitles[group.id] = $0 }
                                )
                            )
                            .textFieldStyle(.roundedBorder)

                            StatusPill(text: "\(group.entries.count) 卷", tint: .accentColor)
                        }

                        Text(group.entries.map(\.title).joined(separator: "  ·  "))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .padding(.leading, 26)
                    }
                    .padding(.vertical, 4)
                }
            }

            Divider()

            HStack {
                if !suggestions.isEmpty {
                    Button("全选") {
                        selectedIds = Set(suggestions.map(\.id))
                    }
                    Button("全不选") {
                        selectedIds.removeAll()
                    }
                }
                Spacer()
                Button("关闭", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                if !suggestions.isEmpty {
                    Button("创建选中合集 (\(selectedIds.count))") {
                        let payload: [(title: String, entryIds: [String])] = suggestions.compactMap { group in
                            guard selectedIds.contains(group.id) else { return nil }
                            let title = (editedTitles[group.id] ?? group.suggestedTitle)
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !title.isEmpty else { return nil }
                            return (title: title, entryIds: group.entries.map(\.id))
                        }
                        onCreate(payload)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedIds.isEmpty)
                }
            }
            .padding()
        }
        .frame(width: 580, height: 440)
    }
}

struct AddBooksToCollectionSheet: View {
    let collectionTitle: String
    let candidates: [LibraryEntry]
    let onConfirm: ([String]) -> Void
    let onCancel: () -> Void

    @State private var query = ""
    @State private var selectedIds: Set<String> = []

    private var filtered: [LibraryEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return candidates }
        return candidates.filter {
            $0.title.lowercased().contains(q) || $0.path.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("向「\(collectionTitle)」添加漫画")
                        .font(.headline)
                    Text("仅显示尚未归入其他合集的散本")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding([.horizontal, .top])
            .padding(.bottom, 10)

            TextField("搜索书名或路径…", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal)
                .padding(.bottom, 10)

            Divider()

            if filtered.isEmpty {
                ContentUnavailableView(
                    candidates.isEmpty ? "没有可添加的散本" : "没有匹配的漫画",
                    systemImage: "books.vertical",
                    description: Text(candidates.isEmpty ? "书库中的漫画都已在合集中" : "换个关键词试试")
                )
            } else {
                List(filtered) { entry in
                    Toggle(
                        isOn: Binding(
                            get: { selectedIds.contains(entry.id) },
                            set: { checked in
                                if checked {
                                    selectedIds.insert(entry.id)
                                } else {
                                    selectedIds.remove(entry.id)
                                }
                            }
                        )
                    ) {
                        HStack(spacing: 8) {
                            Text(entry.title)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text("\(entry.kind.uppercased()) · \(entry.pageCount) 页")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Divider()

            HStack {
                if !filtered.isEmpty {
                    Button("全选当前") {
                        for entry in filtered {
                            selectedIds.insert(entry.id)
                        }
                    }
                    Button("清空") {
                        selectedIds.removeAll()
                    }
                }
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("添加 (\(selectedIds.count))") {
                    let chosen = candidates.filter { selectedIds.contains($0.id) }.map(\.id)
                    onConfirm(chosen)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedIds.isEmpty)
            }
            .padding()
        }
        .frame(width: 500, height: 420)
    }
}

private struct FlowTagLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if rowWidth > 0 && rowWidth + spacing + size.width > maxWidth {
                totalHeight += rowHeight + lineSpacing
                maxRowWidth = max(maxRowWidth, rowWidth)
                rowWidth = size.width
                rowHeight = size.height
            } else {
                rowWidth = rowWidth == 0 ? size.width : rowWidth + spacing + size.width
                rowHeight = max(rowHeight, size.height)
            }
        }
        maxRowWidth = max(maxRowWidth, rowWidth)
        totalHeight += rowHeight
        return CGSize(width: proposal.width ?? maxRowWidth, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

struct BookTagsEditorSheet: View {
    let entry: LibraryEntry
    let existingLibraryTags: [TagCount]
    let onSave: ([String]) -> Void
    let onCancel: () -> Void

    @State private var tags: [String]
    @State private var inputText: String = ""
    @FocusState private var isInputFocused: Bool

    init(
        entry: LibraryEntry,
        existingLibraryTags: [TagCount],
        onSave: @escaping ([String]) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.entry = entry
        self.existingLibraryTags = existingLibraryTags
        self.onSave = onSave
        self.onCancel = onCancel
        _tags = State(initialValue: entry.tags)
    }

    private var suggestedTags: [TagCount] {
        let current = Set(tags.map { $0.lowercased() })
        return existingLibraryTags.filter { !current.contains($0.tag.lowercased()) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("编辑标签")
                    .font(.headline)
                Text(entry.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("当前标签")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                if tags.isEmpty {
                    Text("尚未添加标签，可在下方输入或从常用标签快速添加")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                } else {
                    FlowTagLayout(spacing: 6, lineSpacing: 6) {
                        ForEach(tags, id: \.self) { tag in
                            HStack(spacing: 4) {
                                Text(tag)
                                    .font(.caption.weight(.medium))
                                Button {
                                    removeTag(tag)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("移除标签")
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                TextField("输入新标签，支持逗号分隔或回车添加", text: $inputText)
                    .textFieldStyle(.roundedBorder)
                    .focused($isInputFocused)
                    .onSubmit {
                        commitInputText()
                    }
                    .onChange(of: inputText) { _, newValue in
                        if newValue.contains(",") || newValue.contains("，") {
                            commitInputText()
                        }
                    }

                Button("添加") {
                    commitInputText()
                }
                .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !suggestedTags.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("书库已有标签（点击快速添加）")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    ScrollView {
                        FlowTagLayout(spacing: 6, lineSpacing: 6) {
                            ForEach(suggestedTags) { item in
                                Button {
                                    appendTag(item.tag)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "plus")
                                            .font(.system(size: 9, weight: .bold))
                                        Text(item.tag)
                                            .font(.caption)
                                        Text("\(item.count)")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.primary.opacity(0.06), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 110)
                }
            }

            Divider()

            HStack {
                if !tags.isEmpty {
                    Button("清空标签", role: .destructive) {
                        tags.removeAll()
                    }
                }
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    commitInputText()
                    onSave(tags)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .frame(width: 460)
        .onAppear {
            DispatchQueue.main.async {
                isInputFocused = true
            }
        }
    }

    private func commitInputText() {
        let parts = inputText.split(whereSeparator: { $0 == "," || $0 == "，" })
        for part in parts {
            appendTag(String(part))
        }
        inputText = ""
    }

    private func appendTag(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !tags.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            tags.append(trimmed)
        }
    }

    private func removeTag(_ target: String) {
        tags.removeAll { $0 == target }
    }
}

struct LibraryStatsSheet: View {
    let stats: LibraryReadingStats
    let selectedTag: String?
    let onSelectTag: (String) -> Void
    let onClose: () -> Void

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("阅读统计")
                        .font(.headline)
                    Text("书库概览与常用标签分布")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            LazyVGrid(columns: columns, spacing: 10) {
                statCard(
                    title: "总藏书",
                    value: "\(stats.totalBooks)",
                    icon: "books.vertical.fill",
                    tint: .blue
                )
                statCard(
                    title: "合集数",
                    value: "\(stats.collectionCount)",
                    icon: "rectangle.stack.fill",
                    tint: .indigo
                )
                statCard(
                    title: "已读完",
                    value: "\(stats.finishedCount)",
                    icon: "checkmark.circle.fill",
                    tint: .green
                )
                statCard(
                    title: "在读",
                    value: "\(stats.readingCount)",
                    icon: "book.fill",
                    tint: .orange
                )
                statCard(
                    title: "收藏",
                    value: "\(stats.starredCount)",
                    icon: "star.fill",
                    tint: .yellow
                )
                statCard(
                    title: "总阅读时长",
                    value: LibraryStatsHelper.formatReadDuration(stats.totalReadSeconds),
                    icon: "clock.fill",
                    tint: .purple
                )
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("常用标签")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if !stats.allTags.isEmpty {
                        Text("点击标签立即筛选书架")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if stats.allTags.isEmpty {
                    Text("还没有为漫画添加自定义标签，可在漫画右键菜单中选择「编辑标签…」")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    ScrollView {
                        FlowTagLayout(spacing: 8, lineSpacing: 8) {
                            ForEach(stats.allTags) { item in
                                let active = selectedTag?.caseInsensitiveCompare(item.tag) == .orderedSame
                                Button {
                                    onSelectTag(item.tag)
                                } label: {
                                    HStack(spacing: 5) {
                                        Text("#\(item.tag)")
                                            .font(.callout.weight(active ? .semibold : .regular))
                                        Text("\(item.count)")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(active ? Color.accentColor : Color.secondary)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(
                                        active ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.06),
                                        in: Capsule()
                                    )
                                    .foregroundStyle(active ? Color.accentColor : Color.primary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 150)
                }
            }

            Divider()

            HStack {
                Spacer()
                Button("完成", action: onClose)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 520)
    }

    private func statCard(title: String, value: String, icon: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.title3.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(11)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
