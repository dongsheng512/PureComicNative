import DaemonClient
import DesignSystem
import SwiftUI

public struct JobQueuePopoverView: View {
    @Bindable var vm: EnhanceViewModel

    public init(vm: EnhanceViewModel) {
        self.vm = vm
    }

    private var activeJobs: [JobStatus] {
        vm.jobs.filter { EnhanceFormatters.isJobActive($0.state) }
    }

    private var finishedJobs: [JobStatus] {
        vm.jobs.filter { !EnhanceFormatters.isJobActive($0.state) }
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("任务队列")
                    .font(.headline)
                if !activeJobs.isEmpty {
                    StatusPill(text: "\(activeJobs.count) 进行中", tint: .accentColor)
                }
                Spacer()
                Button("清理已结束") {
                    Task { await vm.clearFinishedJobs() }
                }
                .controlSize(.small)
                .disabled(finishedJobs.isEmpty)

                Button {
                    Task { await vm.refreshJobs() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("刷新队列")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            if vm.jobs.isEmpty {
                ContentUnavailableView(
                    "暂无任务",
                    systemImage: "tray",
                    description: Text("在「增强」页面提交整本任务后，将在此实时显示进度")
                )
                .frame(height: 220)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if !activeJobs.isEmpty {
                            Text("进行中")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)

                            ForEach(activeJobs) { job in
                                jobCard(job)
                            }
                        }

                        if !finishedJobs.isEmpty {
                            Text("历史记录")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.top, activeJobs.isEmpty ? 0 : 6)

                            ForEach(finishedJobs) { job in
                                jobCard(job)
                            }
                        }
                    }
                    .padding(12)
                }
                .frame(maxHeight: 400)
            }
        }
        .frame(width: 420)
        .task {
            await vm.refreshJobs()
        }
    }

    private func jobCard(_ job: JobStatus) -> some View {
        let title = URL(fileURLWithPath: job.source).lastPathComponent
        let active = EnhanceFormatters.isJobActive(job.state)
        let progress = job.pagesTotal > 0 ? Double(job.pagesDone) / Double(job.pagesTotal) : 0

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer()
                StatusPill(
                    text: EnhanceFormatters.jobStateLabel(job.stage ?? job.state),
                    tint: stateColor(job.state)
                )
            }

            if active {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)

                HStack {
                    Text("\(job.pagesDone)/\(job.pagesTotal) 页")
                        .monospacedDigit()
                    if let eta = job.etaSec {
                        Text("· 剩余 \(EnhanceFormatters.formatEta(eta))")
                    }
                    Spacer()
                    Button("取消") {
                        Task { await vm.cancelJob(job.jobId) }
                    }
                    .controlSize(.mini)
                    .tint(.red)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                if let err = job.error {
                    Text(err.message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
                HStack(spacing: 8) {
                    if let out = job.outputPath {
                        Button("打开阅读") {
                            Task { await vm.onOpenOutput?(out, title, job.jobId) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)

                        Button("Finder") {
                            vm.revealInFinder(out)
                        }
                        .controlSize(.mini)
                    }
                    if job.state == "failed" || job.state == "cancelled" {
                        Button("重试") {
                            Task { await vm.retryJob(job.jobId) }
                        }
                        .controlSize(.mini)
                    }
                    Spacer()
                    Button("移除", role: .destructive) {
                        Task { await vm.removeJob(job.jobId) }
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.mini)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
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
