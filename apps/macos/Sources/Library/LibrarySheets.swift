import DaemonClient
import SwiftUI

struct ScanPreviewSheet: View {
    let preview: LibraryScanPreview
    let onConfirm: ([String]) -> Void
    let onCancel: () -> Void

    @State private var selectedPaths: Set<String>

    init(
        preview: LibraryScanPreview,
        onConfirm: @escaping ([String]) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.preview = preview
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        let initial = preview.candidates.filter { !$0.alreadyInLibrary }.map(\.path)
        _selectedPaths = State(initialValue: Set(initial))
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
                    onConfirm(Array(selectedPaths))
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedPaths.isEmpty)
            }
            .padding()
        }
        .frame(width: 620, height: 460)
    }
}

struct WatchFoldersSheet: View {
    @Bindable var vm: LibraryViewModel
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("监控目录")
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
                    "暂无监控目录",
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
    let onSubmit: (String) -> Void
    let onCancel: () -> Void

    @State private var title: String

    init(
        mode: CollectionNameDialogMode,
        onSubmit: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.mode = mode
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        switch mode {
        case .create:
            _title = State(initialValue: "")
        case .rename(_, let current):
            _title = State(initialValue: current)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(modeTitle)
                .font(.headline)

            TextField("合集名称", text: $title)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    submitIfValid()
                }

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                Button("确定") {
                    submitIfValid()
                }
                .buttonStyle(.borderedProminent)
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding()
        .frame(width: 340)
    }

    private var modeTitle: String {
        switch mode {
        case .create(let ids):
            return "新建合集（\(ids.count) 本）"
        case .rename:
            return "重命名合集"
        }
    }

    private func submitIfValid() {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onSubmit(trimmed)
    }
}
