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
        let clampedCurrentScale = Int(draftProfile.clampedScale(UInt8(clamping: vm.enhanceScale)))
        let clampedDraftScale = Int(draftProfile.clampedScale(UInt8(clamping: draftScale)))
        let engineDirty = draftEngineId != vm.selectedEngineId
        let scaleDirty = draftProfile.scales.count > 1 && clampedDraftScale != clampedCurrentScale
        let noiseDirty = draftProfile.supportsNoise && draftNoise != vm.enhanceNoise
        let showHybridToggle = (draftProfile.id == "apisr-coreml" && clampedDraftScale == 2)
        let hybridDirty = showHybridToggle && (draftHybridBwRouting != vm.hybridBwRouting)
        let isDirty = engineDirty || scaleDirty || noiseDirty || hybridDirty
        let activeSummary = vm.selectedProfile.scales.count > 1
            ? "\(vm.selectedProfile.displayName) \(vm.enhanceScale)×"
            : vm.selectedProfile.displayName
        let recommendation = contentRecommendation(draftEngineId: draftEngineId)

        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Circle()
                    .fill(vm.aiEnhanceOn ? Color.green : Color.secondary.opacity(0.45))
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 1) {
                    Text("AI 实时超分")
                        .font(.headline)
                    Text(vm.aiEnhanceOn ? "已开启 · \(activeSummary)" : "未开启")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: $vm.aiEnhanceOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            if let rec = recommendation {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                    Text(rec.message)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("切换") {
                        let targetProfile = EngineCatalog.profile(id: rec.targetEngineId, in: vm.engines)
                        draftEngineId = rec.targetEngineId
                        draftScale = Int(targetProfile.clampedScale(UInt8(rec.targetScale)))
                        if let clampedNoise = targetProfile.clampedNoise(Int8(draftNoise)) {
                            draftNoise = Int(clampedNoise)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("超分引擎")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                let engineListRows = VStack(alignment: .leading, spacing: 3) {
                    ForEach(vm.engineProfiles) { eng in
                        let selected = draftEngineId == eng.id
                        Button {
                            if eng.available {
                                draftEngineId = eng.id
                                draftScale = Int(eng.clampedScale(UInt8(clamping: draftScale)))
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
                                    .lineLimit(1)
                                Text(eng.sceneTag)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(
                                        selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06),
                                        in: Capsule()
                                    )
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                Spacer()
                                if !eng.available {
                                    Text("未安装")
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                }
                                Text(eng.scalesLabel)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(selected ? Color.accentColor.opacity(0.11) : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .contentShape(Rectangle())
                            .hoverHighlight(cornerRadius: 6)
                        }
                        .buttonStyle(.plain)
                        .help(eng.available ? eng.subtitle : (eng.detail.isEmpty ? "未安装" : eng.detail))
                        .opacity(eng.available ? 1 : 0.45)
                        .disabled(!eng.available)
                    }
                }

                if vm.engineProfiles.count > 6 {
                    ScrollView {
                        engineListRows
                    }
                    .frame(height: 180)
                } else {
                    engineListRows
                }
            }

            if draftProfile.id == "mangajanai-coreml" {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                    Text("黑白页保留细腻网点并优化黑墨白纸，彩页原生支持")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            HStack {
                Text("放大倍率")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if draftProfile.scales.count > 1 {
                    Picker("倍率", selection: Binding(
                        get: { clampedDraftScale },
                        set: { draftScale = $0 }
                    )) {
                        ForEach(draftProfile.scales, id: \.self) { s in
                            Text("\(s)×").tag(Int(s))
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 120)
                } else {
                    Text("模型原生 \(draftProfile.defaultScale)×")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if draftProfile.supportsNoise {
                VStack(alignment: .leading, spacing: 4) {
                    Text("降噪等级")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("降噪", selection: $draftNoise) {
                        ForEach(draftProfile.noiseOptions) { opt in
                            Text(opt.shortLabel).tag(Int(opt.level))
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
            }

            if showHybridToggle {
                Toggle("黑白页自动护网点 (MangaJaNai)", isOn: $draftHybridBwRouting)
                    .font(.caption)
            }

            if isDirty {
                HStack(spacing: 8) {
                    Button("放弃") {
                        draftEngineId = vm.selectedEngineId
                        draftScale = Int(vm.selectedProfile.clampedScale(UInt8(clamping: vm.enhanceScale)))
                        draftNoise = vm.enhanceNoise
                        draftHybridBwRouting = vm.hybridBwRouting
                    }
                    .controlSize(.small)
                    Spacer()
                    Button(vm.aiEnhanceOn ? "应用并重新增强" : "应用并开启增强") {
                        vm.applyAiConfig(
                            engineId: draftEngineId,
                            scale: clampedDraftScale,
                            noise: draftNoise,
                            hybridBwRouting: showHybridToggle ? draftHybridBwRouting : nil,
                            enableIfOff: true
                        )
                        showAiPopover = false
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!draftProfile.available)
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
        .fixedSize(horizontal: false, vertical: true)
    }

    private struct AiContentRecommendation {
        let targetEngineId: String
        let targetScale: Int
        let message: String
    }

    private func contentRecommendation(draftEngineId: String) -> AiContentRecommendation? {
        switch vm.detectedContentKind {
        case .monochrome:
            guard draftEngineId != "mangajanai-coreml",
                  vm.engineProfiles.contains(where: { $0.id == "mangajanai-coreml" && $0.available }) else {
                return nil
            }
            return AiContentRecommendation(
                targetEngineId: "mangajanai-coreml",
                targetScale: 2,
                message: "检测到黑白漫画 · 推荐 MangaJaNai"
            )
        case .color:
            guard draftEngineId == "mangajanai-coreml",
                  vm.engineProfiles.contains(where: { $0.id == "apisr-coreml" && $0.available }) else {
                return nil
            }
            return AiContentRecommendation(
                targetEngineId: "apisr-coreml",
                targetScale: 2,
                message: "检测到彩漫 · 推荐 APISR 2×"
            )
        case .unknown:
            return nil
        }
    }
}
