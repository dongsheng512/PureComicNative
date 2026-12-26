import DaemonClient
import DesignSystem
import SwiftUI

extension ReaderRootView {
    var aiPrimaryTooltip: String {
        if !vm.aiEnhanceOn {
            return "一键开启 AI 超分增强 (⌘⇧A)"
        }
        switch vm.visibleEnhanceState {
        case .none:
            if vm.isEnhancing {
                return "正在增强当前页（点击暂停）"
            }
            return "AI 增强已开启（点击关闭）"
        case .partial(let done, let total):
            if vm.isEnhancing {
                return "已增强 \(done)/\(total) 页，正在精修其余页 · 按住 C 对比原图"
            }
            return "部分页面已增强 (\(done)/\(total)) · 按住 C 对比原图"
        case .complete:
            return "当前页已增强 · 按住 C 对比原图（点击关闭）"
        }
    }

    var aiPopover: some View {
        let draftProfile = EngineCatalog.profile(id: draftEngineId, in: vm.engines)
        let engineDirty = draftEngineId != vm.selectedEngineId
        let noiseDirty = draftProfile.supportsNoise && draftNoise != vm.enhanceNoise
        let isDirty = engineDirty || noiseDirty

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(vm.aiEnhanceOn ? Color.green : Color.secondary.opacity(0.45))
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 1) {
                    Text("AI 实时超分")
                        .font(.headline)
                    Text(vm.aiEnhanceOn ? "已开启 · \(vm.selectedProfile.displayName)" : "未开启")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: $vm.aiEnhanceOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("超分引擎")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ForEach(vm.engineProfiles) { eng in
                    let selected = draftEngineId == eng.id
                    Button {
                        if eng.available {
                            draftEngineId = eng.id
                            if let clamped = eng.clampedNoise(Int8(draftNoise)) {
                                draftNoise = Int(clamped)
                            }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 13))
                                .foregroundStyle(selected ? Color.accentColor : .secondary)
                            Text(eng.displayName)
                                .font(.callout.weight(selected ? .semibold : .regular))
                            Spacer()
                            Text("\(eng.defaultScale)×")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(selected ? Color.accentColor.opacity(0.11) : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .contentShape(Rectangle())
                        .hoverHighlight(cornerRadius: 6)
                    }
                    .buttonStyle(.plain)
                    .opacity(eng.available ? 1 : 0.45)
                    .disabled(!eng.available)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("降噪等级")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !draftProfile.supportsNoise {
                        Text("该模型无独立降噪档位")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                if draftProfile.supportsNoise {
                    Picker("降噪", selection: $draftNoise) {
                        ForEach(draftProfile.noiseOptions) { opt in
                            Text(opt.shortLabel).tag(Int(opt.level))
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                } else {
                    Picker("降噪", selection: .constant(0)) {
                        Text("保守").tag(0)
                        Text("轻度").tag(1)
                        Text("标准").tag(2)
                        Text("强力").tag(3)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .disabled(true)
                    .opacity(0.42)
                }
            }

            if isDirty {
                HStack(spacing: 8) {
                    Button("放弃") {
                        draftEngineId = vm.selectedEngineId
                        draftNoise = vm.enhanceNoise
                    }
                    .controlSize(.small)
                    Spacer()
                    Button(vm.aiEnhanceOn ? "应用并重新增强" : "应用并开启增强") {
                        vm.applyAiConfig(engineId: draftEngineId, noise: draftNoise, enableIfOff: true)
                        showAiPopover = false
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.top, 2)
            }

            if vm.aiEnhanceOn {
                Toggle("临时对比原图 (或按住 C)", isOn: $vm.showOriginalComparison)
                    .font(.caption)
            }

            if let msg = vm.enhanceMessage {
                HStack(spacing: 6) {
                    if vm.isEnhancing {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if vm.isEnhancing {
                        Button("取消") {
                            Task { await vm.cancelEnhance() }
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.red)
                    }
                }
            }

            Divider()

            HStack {
                if let stats = vm.enhanceCacheStats {
                    let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(stats.bytes), countStyle: .file)
                    Text("缓存：\(stats.files) 页 · \(sizeStr)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("缓存统计加载中…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(confirmingClearCache ? "确认清空？" : "清空缓存") {
                    if confirmingClearCache {
                        clearConfirmTask?.cancel()
                        confirmingClearCache = false
                        Task { await vm.clearEnhanceCache() }
                    } else {
                        confirmingClearCache = true
                        clearConfirmTask?.cancel()
                        clearConfirmTask = Task {
                            try? await Task.sleep(for: .seconds(3))
                            if !Task.isCancelled {
                                confirmingClearCache = false
                            }
                        }
                    }
                }
                .buttonStyle(.borderless)
                .foregroundStyle(confirmingClearCache ? Color.red : Color.primary)
                .disabled((vm.enhanceCacheStats?.files ?? 0) == 0)
            }
        }
        .padding(16)
        .frame(width: 320)
    }
}
