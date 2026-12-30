import DaemonClient
import DesignSystem
import SwiftUI

public enum CacheViewTab: String, CaseIterable, Identifiable {
    case byBook
    case byGroup

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .byBook: return "按漫画"
        case .byGroup: return "按分类"
        }
    }
}

public struct CacheManagerView: View {
    @Bindable var vm: EnhanceViewModel
    @State private var tab: CacheViewTab = .byBook
    @State private var showClearAllConfirm = false

    public init(vm: EnhanceViewModel) {
        self.vm = vm
    }

    public var body: some View {
        VStack(spacing: 0) {
            if let ov = vm.cacheOverview {
                storageHeader(ov)
                Divider()
            }

            if let feedback = vm.lastCacheFeedback {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(feedback)
                        .font(.caption.weight(.medium))
                    Spacer()
                    Button {
                        vm.lastCacheFeedback = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Color.green.opacity(0.10))
                Divider()
            }

            if vm.isLoadingCache && vm.cacheOverview == nil {
                ProgressView("扫描缓存中...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if tab == .byBook {
                byBookList
            } else {
                byGroupList
            }
        }
        .task {
            await vm.refreshCache()
        }
        .alert("释放全部可回收缓存", isPresented: $showClearAllConfirm) {
            Button("确认清理", role: .destructive) {
                Task { await vm.clearAllReclaimableCaches() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            if let ov = vm.cacheOverview {
                Text("将清理全部可安全回收的缓存（约 \(EnhanceFormatters.formatBytes(ov.reclaimableBytes))），正在进行的任务与书库原文件不受影响。")
            } else {
                Text("将清理全部可安全回收的缓存，正在进行的任务与书库原文件不受影响。")
            }
        }
    }

    private func storageHeader(_ ov: CacheOverview) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("已用缓存 \(EnhanceFormatters.formatBytes(ov.totalBytes))")
                        .font(.headline.monospacedDigit())
                    Text("可安全回收 \(EnhanceFormatters.formatBytes(ov.reclaimableBytes))" +
                         (ov.freeBytes.map { " · 磁盘剩余 \(EnhanceFormatters.formatBytes($0))" } ?? ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Picker("视图", selection: $tab) {
                    ForEach(CacheViewTab.allCases) { t in
                        Text(t.label).tag(t)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 132)

                Button {
                    showClearAllConfirm = true
                } label: {
                    if vm.isClearingCache {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("一键清理")
                    }
                }
                .controlSize(.small)
                .disabled(ov.reclaimableBytes == 0 || vm.isClearingCache)

                Button {
                    Task { await vm.refreshCache() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("刷新缓存统计")
            }

            CapacityBarView(
                segments: ov.groups.map { g in
                    CapacitySegment(
                        id: g.id.rawValue,
                        label: shortGroupLabel(g.id),
                        bytes: g.bytes,
                        color: groupColor(g.id)
                    )
                },
                totalBytes: ov.totalBytes
            )

            // Color legend so segments are readable in both tabs
            HStack(spacing: 12) {
                ForEach(ov.groups) { g in
                    HStack(spacing: 4) {
                        Circle()
                            .fill(groupColor(g.id))
                            .frame(width: 7, height: 7)
                        Text(shortGroupLabel(g.id))
                            .foregroundStyle(.secondary)
                        Text(EnhanceFormatters.formatBytes(g.bytes))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                    .font(.caption2)
                }
                Spacer()
            }
        }
        .padding(14)
    }

    private func shortGroupLabel(_ id: CacheGroupId) -> String {
        switch id {
        case .mobi: return "电子书"
        case .reader: return "阅读原图"
        case .readerEnhance: return "AI 增强"
        case .covers: return "封面"
        case .jobs: return "任务"
        }
    }

    private func groupColor(_ id: CacheGroupId) -> Color {
        switch id {
        case .mobi: return .purple
        case .reader: return .blue
        case .readerEnhance: return .teal
        case .covers: return .orange
        case .jobs: return .pink
        }
    }

    @ViewBuilder
    private var byBookList: some View {
        if vm.bookCaches.isEmpty {
            ContentUnavailableView("暂无缓存", systemImage: "internaldrive", description: Text("阅读或增强漫画后产生的缓存会在此按书聚合显示"))
        } else {
            List {
                ForEach(vm.bookCaches) { book in
                    DisclosureGroup {
                        ForEach(book.parts) { part in
                            HStack {
                                Circle()
                                    .fill(groupColor(part.group))
                                    .frame(width: 7, height: 7)
                                Text(EnhanceFormatters.cacheGroupLabel(part.group))
                                    .font(.caption)
                                Spacer()
                                Text("\(part.files) 个文件 · \(EnhanceFormatters.formatBytes(part.bytes))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(book.title ?? "未归属缓存 (\(book.key))")
                                    .font(.callout.weight(.medium))
                                    .lineLimit(1)
                                Text("\(book.files) 个文件 · 总计 \(EnhanceFormatters.formatBytes(book.bytes))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("清理") {
                                Task { await vm.clearBookCache(book) }
                            }
                            .controlSize(.small)
                            .disabled(book.busy || book.reclaimBytes == 0)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var byGroupList: some View {
        if let ov = vm.cacheOverview {
            List {
                ForEach(ov.groups) { group in
                    DisclosureGroup {
                        if let entries = vm.groupEntries[group.id] {
                            if entries.isEmpty {
                                Text("无明细条目")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(entries) { entry in
                                    HStack {
                                        Text(entry.title ?? entry.key)
                                            .font(.callout)
                                            .lineLimit(1)
                                        Spacer()
                                        Text(EnhanceFormatters.formatBytes(entry.bytes))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        Button("清理") {
                                            Task { await vm.clearCacheEntry(group: group.id, key: entry.key) }
                                        }
                                        .buttonStyle(.borderless)
                                        .controlSize(.small)
                                        .disabled(entry.reclaimBytes == 0)
                                    }
                                }
                            }
                        } else {
                            ProgressView("加载明细...")
                                .controlSize(.small)
                                .task {
                                    await vm.loadGroupEntries(group.id)
                                }
                        }
                    } label: {
                        HStack {
                            Circle()
                                .fill(groupColor(group.id))
                                .frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(EnhanceFormatters.cacheGroupLabel(group.id))
                                    .font(.callout.weight(.medium))
                                Text(EnhanceFormatters.cacheGroupDescription(group.id))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(EnhanceFormatters.formatBytes(group.bytes))
                                    .font(.callout.monospacedDigit())
                                Text("可回收 \(EnhanceFormatters.formatBytes(group.reclaimBytes))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Button("清空") {
                                Task { await vm.clearCacheGroup(group.id) }
                            }
                            .controlSize(.small)
                            .disabled(group.busy || group.reclaimBytes == 0)
                        }
                    }
                }
            }
        }
    }
}
