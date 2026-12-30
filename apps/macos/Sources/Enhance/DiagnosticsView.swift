import AppKit
import DaemonClient
import DesignSystem
import SwiftUI

public struct DiagnosticsView: View {
    @Bindable var vm: EnhanceViewModel
    let daemonPid: Int32?
    let restartCount: Int
    let protocolVersion: Int?
    let protocolWarning: String?

    @State private var copiedFeedback = false

    public init(
        vm: EnhanceViewModel,
        daemonPid: Int32?,
        restartCount: Int,
        protocolVersion: Int? = nil,
        protocolWarning: String? = nil
    ) {
        self.vm = vm
        self.daemonPid = daemonPid
        self.restartCount = restartCount
        self.protocolVersion = protocolVersion
        self.protocolWarning = protocolWarning
    }

    public var body: some View {
        VStack(spacing: 0) {
            healthStrip
            if let protocolWarning {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(protocolWarning)
                        .font(.caption)
                        .foregroundStyle(.red)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.red.opacity(0.08))
            }
            Divider()

            Form {
                Section("运行态") {
                    LabeledContent("守护进程 PID", value: daemonPid.map(String.init) ?? "未运行")
                    LabeledContent(
                        "协议版本",
                        value: protocolVersion.map { "v\($0) (期望 v\(DaemonProtocol.supportedVersion))" } ?? "未知"
                    )
                    LabeledContent("自动恢复次数", value: "\(restartCount)")
                    if let report = vm.doctorReport {
                        LabeledContent("核心版本", value: report.appVersion)
                        LabeledContent("系统平台", value: "\(report.os) / \(report.arch) (\(report.hostTarget))")
                        LabeledContent("工作目录") {
                            HStack(spacing: 6) {
                                Text(report.workRoot)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Button("打开") {
                                    NSWorkspace.shared.open(URL(fileURLWithPath: report.workRoot))
                                }
                                .controlSize(.mini)
                            }
                        }
                        if let free = report.freeWorkBytes {
                            LabeledContent("工作盘剩余", value: EnhanceFormatters.formatBytes(free))
                        }
                    }
                }

                Section("AI 超分模型 (Golden 3)") {
                    ForEach(vm.engineProfiles) { eng in
                        HStack(spacing: 8) {
                            Circle()
                                .fill(eng.available ? Color.green : Color.red)
                                .frame(width: 7, height: 7)
                            Text(eng.displayName)
                                .font(.callout.weight(.medium))
                            Text(eng.sceneTag)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(eng.scalesLabel)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text(eng.available ? "已就绪" : "未安装")
                                .font(.caption)
                                .foregroundStyle(eng.available ? Color.green : Color.red)
                        }
                    }

                    if let report = vm.doctorReport {
                        ForEach(report.gpus) { gpu in
                            LabeledContent("计算设备 #\(gpu.id)", value: gpu.name)
                        }
                        LabeledContent("UnRAR 支持", value: report.unrarFound ? (report.unrarBinary ?? "已找到") : "未安装")
                    }
                }

                Section("诊断包导出") {
                    HStack {
                        Button("刷新诊断") {
                            Task { await vm.refreshDoctor() }
                        }
                        .disabled(vm.isLoadingDoctor)

                        Button("复制诊断摘要") {
                            copySummary()
                        }
                        .disabled(vm.doctorReport == nil)

                        Button("打开日志目录") {
                            let logDir = FileManager.default.homeDirectoryForCurrentUser
                                .appendingPathComponent("Library/Logs/PureComic", isDirectory: true)
                            try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(logDir)
                        }

                        if copiedFeedback {
                            Text("已复制")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }

                        Spacer()

                        Button {
                            Task { await vm.exportDiagnostics() }
                        } label: {
                            if vm.isExportingDiagnostics {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("导出诊断 ZIP")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(vm.isExportingDiagnostics)
                    }

                    if let zip = vm.lastExportPath {
                        HStack {
                            Text(zip)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("在 Finder 中显示") {
                                vm.revealInFinder(zip)
                            }
                        }
                    }
                }

                Section("关于 PureComic") {
                    LabeledContent("版本") {
                        let shortVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
                        Text(shortVer ?? vm.doctorReport?.appVersion ?? "1.0.0")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("技术架构", value: "macOS 原生 SwiftUI + Rust Core ML")
                    LabeledContent("超分模型", value: "APISR RRDB · IllustrationJaNai V3detail · SPAN")
                }
            }
            .formStyle(.grouped)
        }
        .task {
            await vm.refreshDoctor()
            if vm.engines.isEmpty {
                await vm.loadInitialStudioData()
            }
        }
    }

    private var healthStrip: some View {
        HStack(spacing: 12) {
            StatusPill(
                text: daemonPid.map { "Daemon #\($0)" } ?? "Daemon 离线",
                tint: daemonPid != nil ? .green : .red
            )
            if protocolWarning != nil {
                StatusPill(text: "协议版本不兼容", tint: .red)
            }
            if let report = vm.doctorReport {
                StatusPill(
                    text: report.engine.available ? "Core ML 就绪" : "引擎异常",
                    tint: report.engine.available ? .green : .red
                )
                StatusPill(
                    text: "\(report.gpus.count) GPU",
                    tint: report.gpus.isEmpty ? .orange : .blue
                )
                StatusPill(
                    text: report.unrarFound ? "UnRAR 就绪" : "无 UnRAR",
                    tint: report.unrarFound ? .green : .orange
                )
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func copySummary() {
        guard let report = vm.doctorReport else { return }
        let summary = """
        PureComic Diagnostics (\(report.timestamp))
        Version: \(report.appVersion) | \(report.os)/\(report.arch) (\(report.hostTarget))
        Daemon PID: \(daemonPid.map(String.init) ?? "none") | Restarts: \(restartCount)
        Engine: \(report.engine.id) (available=\(report.engine.available)) - \(report.engine.detail)
        GPUs: \(report.gpus.map(\.name).joined(separator: ", "))
        UnRAR: \(report.unrarFound)
        WorkRoot: \(report.workRoot)
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(summary, forType: .string)
        copiedFeedback = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copiedFeedback = false
        }
    }
}
