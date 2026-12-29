import DaemonClient
import DesignSystem
import SwiftUI
import UniformTypeIdentifiers

public struct EnhanceStudioView: View {
    @Bindable var vm: EnhanceViewModel
    private let topBarInset: CGFloat

    @State private var showAdvancedExport = false
    @State private var isDropTargeted = false
    @State private var previewZoom: CGFloat = 1.0

    public init(vm: EnhanceViewModel, topBarInset: CGFloat = 0) {
        self.vm = vm
        self.topBarInset = topBarInset
    }

    public var body: some View {
        HSplitView {
            leftConfigColumn
                .frame(minWidth: 330, idealWidth: 360, maxWidth: 420)

            rightPreviewStage
                .frame(minWidth: 420)
        }
        .task {
            await vm.loadInitialStudioData()
        }
    }

    // MARK: - Left Configuration Column

    private var leftConfigColumn: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    sourceBookCard
                    coreParamsCard
                    advancedExportCard
                }
                .padding(.top, topBarInset + 10)
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }

            Divider()

            stickyBottomFooter
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var sourceBookCard: some View {
        VStack(alignment: .leading, spacing: 10) {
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
                        Text("支持 CBZ / CBR / CB7 / PDF / EPUB / MOBI / 文件夹（多选自动排队）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.3),
                                style: StrokeStyle(lineWidth: 1.5, dash: [6])
                            )
                            .background(
                                isDropTargeted ? Color.accentColor.opacity(0.08) : Color.secondary.opacity(0.04),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                    )
                }
                .buttonStyle(.plain)
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "book.closed.fill")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 38, height: 38)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    VStack(alignment: .leading, spacing: 3) {
                        Text(URL(fileURLWithPath: vm.sourcePath).lastPathComponent)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        HStack(spacing: 6) {
                            if let val = vm.validation {
                                StatusPill(text: "\(val.kind.uppercased()) · \(val.pageCount) 页", tint: .accentColor)
                            }
                            Text(URL(fileURLWithPath: vm.sourcePath).deletingLastPathComponent().path)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }

                    Spacer()

                    HStack(spacing: 6) {
                        Button("批量排队…") {
                            Task { await vm.pickMultipleAndEnqueue() }
                        }
                        .controlSize(.small)

                        Button("更换") {
                            Task { await vm.pickSource() }
                        }
                        .controlSize(.small)
                    }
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
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(isDropTargeted ? Color.accentColor : Color.primary.opacity(0.07), lineWidth: isDropTargeted ? 2 : 1)
        )
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            vm.handleSourceDrop(providers: providers)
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
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(eng.displayName)
                                            .font(.callout.weight(.semibold))
                                        if eng.recommended {
                                            Text("推荐")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1.5)
                                                .background(Color.accentColor, in: Capsule())
                                                .foregroundStyle(.white)
                                        }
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

                                Spacer()

                                Text("\(eng.scalesLabel) · Core ML")
                                    .font(.caption2.monospacedDigit().weight(.medium))
                                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                isSelected ? Color.accentColor.opacity(0.11) : Color.primary.opacity(0.03),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? Color.accentColor : Color.primary.opacity(0.08),
                                        lineWidth: isSelected ? 1.5 : 0.75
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
                        Text("黑白页重建印刷网点，彩页自动护色回退")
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
                    .frame(width: 140)
                    .onChange(of: vm.scale) { _, _ in
                        vm.scheduleEstimateRefresh()
                    }
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("降噪等级")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !profile.supportsNoise {
                        Text("该模型无独立降噪档位")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if profile.supportsNoise {
                    Picker("降噪", selection: $vm.noiseLevel) {
                        ForEach(profile.noiseOptions) { opt in
                            Text(opt.shortLabel).tag(opt.level)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                } else {
                    Picker("降噪", selection: .constant(Int8(0))) {
                        Text("保守").tag(Int8(0))
                        Text("轻度").tag(Int8(1))
                        Text("标准").tag(Int8(2))
                        Text("强力").tag(Int8(3))
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(true)
                    .opacity(0.42)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("质量预设")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("质量预设", selection: $vm.preset) {
                    Text("速度优先").tag("fast")
                    Text("均衡").tag("balanced")
                    Text("画质优先").tag("quality")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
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
                                set: { vm.jpegQuality = UInt8(round($0)) }
                            ),
                            in: 70...100,
                            step: 1
                        )
                        .onChange(of: vm.jpegQuality) { _, _ in
                            vm.scheduleEstimateRefresh()
                        }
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
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }

    private var stickyBottomFooter: some View {
        VStack(alignment: .leading, spacing: 10) {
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
            }

            Button {
                Task { await vm.submitJob() }
            } label: {
                HStack {
                    Spacer()
                    if vm.isSubmitting {
                        ProgressView().controlSize(.small)
                    }
                    Text(vm.resumeHint != nil ? "续跑整本增强" : "开始整本增强")
                        .fontWeight(.semibold)
                    Spacer()
                }
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(vm.sourcePath.isEmpty || vm.isSubmitting)
        }
        .padding(16)
        .background(.regularMaterial)
    }

    // MARK: - Right R1 Comparison Stage

    private var rightPreviewStage: some View {
        ZStack {
            Color(nsColor: NSColor(srgbRed: 0.10, green: 0.10, blue: 0.11, alpha: 1))

            if let before = vm.beforeImage, let after = vm.afterImage {
                BeforeAfterCompareView(
                    beforeImage: before,
                    afterImage: after,
                    zoomScale: previewZoom
                )
                .padding(.top, topBarInset + 36)
                .padding(.bottom, 74)
                .padding(.horizontal, 16)
            } else {
                ContentUnavailableView {
                    Label("R1 单页效果对比舞台", systemImage: "rectangle.split.2x1")
                        .foregroundStyle(.white)
                } description: {
                    Text(
                        vm.sourcePath.isEmpty
                            ? "请先在左侧选择或拖入一本漫画"
                            : "点击下方「生成对比预览」，拖动中线实时对比原图与 Core ML 增强画质"
                    )
                    .foregroundStyle(.white.opacity(0.68))
                } actions: {
                    if !vm.sourcePath.isEmpty {
                        Button("生成第 \(vm.previewPageNumber) 页对比预览") {
                            Task { await vm.generatePreview() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(vm.isPreviewing)
                    }
                }
                .padding(.top, topBarInset)
            }

            // Top-center resolution capsule
            if let res = vm.previewResult {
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
                    .padding(.top, topBarInset + 8)
                    Spacer()
                }
            }

            // Bottom floating Liquid Glass control bar
            VStack {
                Spacer()
                AdaptiveGlassContainer(spacing: 10) {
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
                                    .foregroundStyle(.white.opacity(0.68))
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
                        .opacity(vm.sourcePath.isEmpty || vm.isPreviewing ? 0.45 : 1)
                        .disabled(vm.sourcePath.isEmpty || vm.isPreviewing)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .adaptiveGlassCapsule(interactive: true, tint: Color.black.opacity(0.52))
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                    )
                    .adaptiveGlassFallbackShadow(color: .black.opacity(0.28), radius: 10, y: 3)
                    .foregroundStyle(.white)
                }
                .padding(.bottom, 18)
            }
        }
        .environment(\.colorScheme, .dark)
    }
}
