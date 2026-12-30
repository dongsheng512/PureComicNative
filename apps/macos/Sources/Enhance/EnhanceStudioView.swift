import DaemonClient
import DesignSystem
import SwiftUI
import UniformTypeIdentifiers

public struct EnhanceStudioView: View {
    @Environment(\.colorScheme) private var systemColorScheme
    @Bindable var vm: EnhanceViewModel
    private let topBarInset: CGFloat

    @State private var showAdvancedExport = false
    @State private var isDropTargeted = false
    @State private var isStageDropTargeted = false
    @State private var previewZoom: CGFloat = 1.0

    public init(vm: EnhanceViewModel, topBarInset: CGFloat = 0) {
        self.vm = vm
        self.topBarInset = topBarInset
    }

    private var contentTopPadding: CGFloat {
        max(0, topBarInset - 4)
    }

    public var body: some View {
        HStack(spacing: 16) {
            leftConfigColumn
                .frame(width: 332)
                .padding(.leading, 16)
                .padding(.top, contentTopPadding)
                .padding(.bottom, 16)

            rightPreviewStage
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.top, contentTopPadding)
                .padding(.trailing, 16)
                .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            await vm.loadInitialStudioData()
        }
    }

    // MARK: - Left Configuration Column

    private var leftConfigColumn: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    sourceBookCard
                    coreParamsCard
                    advancedExportCard
                }
                .padding(.bottom, 12)
            }

            Divider()

            stickyBottomFooter
        }
    }

    @ViewBuilder
    private var sourceBookCard: some View {
        if vm.sourcePath.isEmpty {
            Button {
                Task { await vm.pickSource() }
            } label: {
                VStack(spacing: 8) {
                    Image(systemName: "doc.badge.plus")
                        .font(.title2)
                        .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)
                    Text("拖入漫画文件或目录，或点击选择")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                    Text("支持 CBZ / CBR / CB7 / PDF / EPUB / MOBI / 文件夹\n多选自动排队")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .padding(.horizontal, 14)
                .background(
                    isDropTargeted
                        ? Color.accentColor.opacity(0.08)
                        : Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.28),
                            style: StrokeStyle(lineWidth: isDropTargeted ? 1.8 : 1.25, dash: [6])
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                vm.handleSourceDrop(providers: providers)
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "book.closed.fill")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 36, height: 36)
                        .background(
                            Color.accentColor.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )

                    VStack(alignment: .leading, spacing: 3) {
                        Text(URL(fileURLWithPath: vm.sourcePath).lastPathComponent)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        HStack(spacing: 6) {
                            if let val = vm.validation {
                                StatusPill(text: "\(val.kind.uppercased()) · \(val.pageCount) 页", tint: .accentColor)
                            }
                            Text(URL(fileURLWithPath: vm.sourcePath).deletingLastPathComponent().lastPathComponent)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }

                    Spacer(minLength: 4)
                }

                HStack(spacing: 8) {
                    Button("更换") {
                        Task { await vm.pickSource() }
                    }
                    .controlSize(.small)

                    Button("批量排队…") {
                        Task { await vm.pickMultipleAndEnqueue() }
                    }
                    .controlSize(.small)

                    Spacer()
                }

                if let hint = vm.resumeHint {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise.circle.fill")
                        Text(hint.message)
                            .lineLimit(2)
                    }
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }
            .padding(12)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isDropTargeted ? Color.accentColor : Color.primary.opacity(0.07),
                        lineWidth: isDropTargeted ? 2 : 1
                    )
            )
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                vm.handleSourceDrop(providers: providers)
            }
        }
    }

    private var coreParamsCard: some View {
        let profile = vm.selectedProfile
        return VStack(alignment: .leading, spacing: 12) {
            Text("增强参数")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                Text("超分引擎")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                VStack(spacing: 5) {
                    ForEach(vm.engineProfiles) { eng in
                        let isSelected = profile.id == eng.id
                        Button {
                            if eng.available {
                                vm.selectEngine(eng.id)
                            }
                        } label: {
                            HStack(spacing: 9) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(
                                        isSelected
                                            ? AnyShapeStyle(Color.accentColor)
                                            : AnyShapeStyle(.tertiary)
                                    )

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(eng.displayName)
                                            .font(.callout.weight(.semibold))
                                            .lineLimit(1)
                                        if eng.recommended {
                                            Text("推荐")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1.5)
                                                .background(Color.accentColor, in: Capsule())
                                                .foregroundStyle(.white)
                                        }
                                        Text(eng.sceneTag)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1.5)
                                            .background(
                                                isSelected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06),
                                                in: Capsule()
                                            )
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                        if !eng.available {
                                            Text("未安装")
                                                .font(.caption2.weight(.medium))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1.5)
                                                .background(Color.red.opacity(0.14), in: Capsule())
                                                .foregroundStyle(.red)
                                        }
                                    }
                                    Text(eng.subtitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }

                                Spacer(minLength: 4)

                                Text(eng.scalesLabel)
                                    .font(.caption2.monospacedDigit().weight(.medium))
                                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                isSelected ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.025),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? Color.accentColor : Color.primary.opacity(0.07),
                                        lineWidth: isSelected ? 1.4 : 0.75
                                    )
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help(!eng.available && !eng.detail.isEmpty ? eng.detail : eng.subtitle)
                        .opacity(eng.available ? 1 : 0.5)
                        .disabled(!eng.available)
                    }
                }

                if profile.id == "mangajanai-coreml" {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle.fill")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                        Text("黑白页保留细腻网点并优化黑墨白纸，彩页原生支持")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }

            HStack {
                Text("放大倍率")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if profile.scales.count <= 1 {
                    StatusPill(text: "模型原生 \(profile.defaultScale)×", tint: .accentColor)
                } else {
                    Picker("倍率", selection: $vm.scale) {
                        ForEach(profile.scales, id: \.self) { s in
                            Text("\(s)×").tag(s)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 132)
                    .onChange(of: vm.scale) { _, _ in
                        vm.scheduleEstimateRefresh()
                    }
                }
            }

            if profile.supportsNoise {
                VStack(alignment: .leading, spacing: 5) {
                    Text("降噪等级")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Picker("降噪", selection: $vm.noiseLevel) {
                        ForEach(profile.noiseOptions) { opt in
                            Text(opt.shortLabel).tag(opt.level)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: .infinity)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("质量预设")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("质量预设", selection: Binding(
                    get: { vm.preset },
                    set: { vm.applyPreset($0) }
                )) {
                    Text("速度优先").tag("fast")
                    Text("均衡").tag("balanced")
                    Text("画质优先").tag("quality")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: .infinity)
                Text(presetSummaryText(for: vm.preset))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }

    private var advancedExportCard: some View {
        DisclosureGroup("高级导出选项", isExpanded: $showAdvancedExport) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("输出目录")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(vm.outputDir.isEmpty ? "同源目录" : URL(fileURLWithPath: vm.outputDir).lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Button("更改…") {
                        vm.pickOutputDir()
                    }
                    .controlSize(.mini)
                }

                HStack {
                    Text("封装格式")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("封装", selection: $vm.container) {
                        Text("CBZ").tag("cbz")
                        Text("文件夹").tag("folder")
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 140)
                }

                HStack {
                    Text("图像编码")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("编码", selection: $vm.imageFormat) {
                        Text("JPEG").tag("jpeg")
                        Text("PNG").tag("png")
                        Text("WebP").tag("webp")
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 165)
                    .onChange(of: vm.imageFormat) { _, _ in
                        vm.scheduleEstimateRefresh()
                    }
                }

                if vm.imageFormat == "jpeg" {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("JPEG 质量")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(vm.jpegQuality)")
                                .font(.caption.monospacedDigit())
                        }
                        Slider(
                            value: Binding(
                                get: { Double(vm.jpegQuality) },
                                set: { vm.setManualJpegQuality(UInt8(round($0))) }
                            ),
                            in: 70...100,
                            step: 1
                        )
                    }
                } else {
                    Text("无损编码，不压缩画质（导出体积较大）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Text("长边上限")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("长边上限", selection: $vm.outputMaxSide) {
                        Text("不限制").tag(UInt32(0))
                        Text("2400 px").tag(UInt32(2400))
                        Text("3200 px").tag(UInt32(3200))
                        Text("4096 px").tag(UInt32(4096))
                    }
                    .labelsHidden()
                    .frame(width: 120)
                    .onChange(of: vm.outputMaxSide) { _, _ in
                        vm.scheduleEstimateRefresh()
                    }
                }
            }
            .padding(.top, 8)
        }
        .font(.subheadline.weight(.medium))
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }

    private var stickyBottomFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let est = vm.diskEstimate {
                HStack(spacing: 8) {
                    Text("导出约 \(EnhanceFormatters.formatBytes(est.outputBytes))")
                    Text("·")
                    Text("峰值 \(EnhanceFormatters.formatBytes(est.estimateBytes))")
                    Spacer()
                    Text("剩余 \(EnhanceFormatters.formatBytes(est.freeBytes))")
                        .foregroundStyle(est.ok ? Color.secondary : Color.red)
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

                if !est.ok, let msg = est.message {
                    Label(msg, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } else if vm.sourcePath.isEmpty {
                Text("选择或拖入漫画后即可预估体积并开始增强")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }

            Button {
                Task { await vm.submitJob() }
            } label: {
                HStack(spacing: 6) {
                    Spacer()
                    if vm.isSubmitting {
                        ProgressView().controlSize(.small)
                    }
                    Text(vm.resumeHint != nil ? "续跑整本增强" : "开始整本增强")
                        .fontWeight(.semibold)
                    Spacer()
                }
                .padding(.vertical, 3)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.roundedRectangle(radius: 10))
            .controlSize(.large)
            .disabled(vm.sourcePath.isEmpty || vm.isSubmitting)
        }
        .padding(.top, 12)
    }

    // MARK: - Right Comparison Stage (Inset Rounded Card)

    private var rightPreviewStage: some View {
        let hasComparison = (vm.beforeImage != nil && vm.afterImage != nil)
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

        return ZStack {
            if hasComparison {
                Color(nsColor: NSColor(srgbRed: 0.10, green: 0.10, blue: 0.115, alpha: 1))
            } else {
                Color(nsColor: .controlBackgroundColor)
                    .overlay(isStageDropTargeted ? Color.accentColor.opacity(0.08) : Color.clear)
            }

            if let before = vm.beforeImage, let after = vm.afterImage {
                BeforeAfterCompareView(
                    beforeImage: before,
                    afterImage: after,
                    zoomScale: previewZoom
                )
                .padding(.top, 46)
                .padding(.bottom, 68)
                .padding(.horizontal, 16)
            } else if vm.sourcePath.isEmpty {
                ContentUnavailableView {
                    Label("单页画质对比预览", systemImage: "rectangle.split.2x1")
                } description: {
                    Text("拖入或选择一本漫画，即可拖动中线对比原图与 AI 超分细节")
                } actions: {
                    Button("选择漫画…") {
                        Task { await vm.pickSource() }
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                ContentUnavailableView {
                    Label("单页画质对比预览", systemImage: "rectangle.split.2x1")
                } description: {
                    Text("点击生成第 \(vm.previewPageNumber) 页预览，拖动中线实时对比原图与超分画质")
                } actions: {
                    Button {
                        Task { await vm.generatePreview() }
                    } label: {
                        HStack(spacing: 6) {
                            if vm.isPreviewing {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "sparkles")
                            }
                            Text(vm.isPreviewing ? "推理中..." : "生成对比预览")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(vm.isPreviewing)
                }
            }

            // Top-center resolution capsule (only when comparison is shown)
            if hasComparison, let res = vm.previewResult {
                VStack {
                    AdaptiveGlassContainer(spacing: 0) {
                        Text("\(res.widthBefore)×\(res.heightBefore) → \(res.widthAfter)×\(res.heightAfter) · \(res.engine)")
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .adaptiveGlassCapsule(interactive: false, tint: Color.black.opacity(0.52))
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                            )
                            .adaptiveGlassFallbackShadow(color: .black.opacity(0.28), radius: 10, y: 3)
                            .foregroundStyle(.white)
                    }
                    .padding(.top, 12)
                    Spacer()
                }
            }

            // Bottom floating control bar (hidden when no source is selected)
            if !vm.sourcePath.isEmpty {
                VStack {
                    Spacer()
                    previewControlBar(onDarkStage: hasComparison)
                        .padding(.bottom, 16)
                }
            }
        }
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                isStageDropTargeted ? Color.accentColor : Color.primary.opacity(hasComparison ? 0.14 : 0.08),
                lineWidth: isStageDropTargeted ? 2 : 1
            )
        )
        .environment(\.colorScheme, hasComparison ? .dark : systemColorScheme)
        .onDrop(of: [.fileURL], isTargeted: $isStageDropTargeted) { providers in
            vm.handleSourceDrop(providers: providers)
        }
    }

    private func previewControlBar(onDarkStage: Bool) -> some View {
        let useDarkBar = onDarkStage || systemColorScheme == .dark
        let fg: Color = useDarkBar ? .white : .primary
        let tint: Color = useDarkBar ? Color.black.opacity(0.52) : Color.white.opacity(0.55)
        let strokeColor: Color = useDarkBar ? Color.white.opacity(0.14) : Color.primary.opacity(0.10)

        return AdaptiveGlassContainer(spacing: 10) {
            HStack(spacing: 12) {
                if let maxPages = vm.validation?.pageCount, maxPages > 0 {
                    HStack(spacing: 6) {
                        Button {
                            if vm.previewPageNumber > 1 {
                                vm.previewPageNumber -= 1
                            }
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 12, weight: .semibold))
                                .frame(width: 26, height: 26)
                                .contentShape(Circle())
                                .hoverCapsuleHighlight()
                        }
                        .buttonStyle(.plain)
                        .opacity(vm.previewPageNumber <= 1 ? 0.35 : 1)
                        .disabled(vm.previewPageNumber <= 1)

                        Text("第 \(vm.previewPageNumber) / \(maxPages) 页")
                            .font(.caption.monospacedDigit())
                            .frame(minWidth: 74)

                        Button {
                            if vm.previewPageNumber < Int(maxPages) {
                                vm.previewPageNumber += 1
                            }
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .frame(width: 26, height: 26)
                                .contentShape(Circle())
                                .hoverCapsuleHighlight()
                        }
                        .buttonStyle(.plain)
                        .opacity(vm.previewPageNumber >= Int(maxPages) ? 0.35 : 1)
                        .disabled(vm.previewPageNumber >= Int(maxPages))
                    }

                    Divider()
                        .frame(height: 16)
                }

                if vm.beforeImage != nil {
                    Button {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            if previewZoom < 1.5 {
                                previewZoom = 2.0
                            } else if previewZoom < 2.5 {
                                previewZoom = 3.0
                            } else {
                                previewZoom = 1.0
                            }
                        }
                    } label: {
                        let labelText = previewZoom > 2.5 ? "3× 微距" : (previewZoom > 1.2 ? "2× 细节" : "1× 适应")
                        Label(labelText, systemImage: "magnifyingglass")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .frame(height: 26)
                            .contentShape(Capsule())
                            .hoverCapsuleHighlight()
                    }
                    .buttonStyle(.plain)

                    if previewZoom > 1.05 {
                        Text("拖动画面平移")
                            .font(.caption2)
                            .foregroundStyle(useDarkBar ? Color.white.opacity(0.68) : Color.secondary)
                    }

                    Divider()
                        .frame(height: 16)
                }

                Button {
                    Task { await vm.generatePreview() }
                } label: {
                    HStack(spacing: 6) {
                        if vm.isPreviewing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "sparkles")
                        }
                        Text(vm.isPreviewing ? "推理中..." : "生成对比预览")
                            .font(.callout.weight(.medium))
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .contentShape(Capsule())
                    .hoverCapsuleHighlight()
                }
                .buttonStyle(.plain)
                .opacity(vm.isPreviewing ? 0.45 : 1)
                .disabled(vm.isPreviewing)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .adaptiveGlassCapsule(interactive: true, tint: tint)
            .overlay(
                Capsule()
                    .strokeBorder(strokeColor, lineWidth: 0.75)
            )
            .adaptiveGlassFallbackShadow(color: .black.opacity(useDarkBar ? 0.28 : 0.12), radius: 10, y: 3)
            .foregroundStyle(fg)
        }
    }

    private func presetSummaryText(for preset: String) -> String {
        switch preset {
        case "fast":
            return "速度优先：紧缩输入上限 + 极速直拼 · 导出快"
        case "quality":
            return "画质优先：完整输入上限 + 羽化接缝"
        default:
            return "均衡：推荐分辨率 + 羽化接缝（默认）"
        }
    }
}
