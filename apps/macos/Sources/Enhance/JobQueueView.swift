import DaemonClient
import SwiftUI

public struct JobQueueView: View {
    @Bindable var vm: EnhanceViewModel

    public init(vm: EnhanceViewModel) {
        self.vm = vm
    }

    public var body: some View {
        Group {
            if vm.isLoadingJobs && vm.jobs.isEmpty {
                ProgressView("加载任务队列...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if vm.jobs.isEmpty {
                ContentUnavailableView(
                    "暂无增强任务",
                    systemImage: "tray",
                    description: Text("在「整本增强」工坊提交任务后，可在此实时查看进度、ETA 与一键重试")
                )
            } else {
                List {
                    ForEach(vm.jobs) { job in
                        jobRow(job)
                    }
                }
            }
        }
        .navigationTitle("任务队列")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("清理已结束") {
                    Task { await vm.clearFinishedJobs() }
                }
                .disabled(vm.jobs.allSatisfy { EnhanceFormatters.isJobActive($0.state) })

                Button {
                    Task { await vm.refreshJobs() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
            }
        }
        .task {
            await vm.refreshJobs()
        }
    }

    private func jobRow(_ job: JobStatus) -> some View {
        let title = URL(fileURLWithPath: job.source).lastPathComponent
        let active = EnhanceFormatters.isJobActive(job.state)
        let progress = job.pagesTotal > 0 ? Double(job.pagesDone) / Double(job.pagesTotal) : 0

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)

                Spacer()

                Text(EnhanceFormatters.jobStateLabel(job.stage ?? job.state))
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(stateColor(job.state).opacity(0.15), in: Capsule())
                    .foregroundStyle(stateColor(job.state))
            }

            if active {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)

                HStack {
                    Text("\(job.pagesDone) / \(job.pagesTotal) 页")
                        .monospacedDigit()
                    if let eta = job.etaSec {
                        Text("· 剩余约 \(EnhanceFormatters.formatEta(eta))")
                    }
                    if let msg = job.message, !msg.isEmpty {
                        Text("· \(msg)")
                            .lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else if let err = job.error {
                Text(err.message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            } else if let out = job.outputPath {
                Text(out)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            HStack(spacing: 10) {
                if let out = job.outputPath, !active {
                    Button("打开阅读") {
                        Task { await vm.onOpenOutput?(out, title, job.jobId) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button("在 Finder 中显示") {
                        vm.revealInFinder(out)
                    }
                    .controlSize(.small)
                }

                if active {
                    Button("取消") {
                        Task { await vm.cancelJob(job.jobId) }
                    }
                    .controlSize(.small)
                    .tint(.red)
                } else {
                    if job.state == "failed" || job.state == "cancelled" {
                        Button("重试") {
                            Task { await vm.retryJob(job.jobId) }
                        }
                        .controlSize(.small)
                    }
                    Button("移除", role: .destructive) {
                        Task { await vm.removeJob(job.jobId) }
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(.vertical, 6)
    }

    private func stateColor(_ state: String) -> Color {
        switch state {
        case "done", "completed": return .green
        case "failed": return .red
        case "cancelled": return .orange
        default: return .accentColor
        }
    }
}
