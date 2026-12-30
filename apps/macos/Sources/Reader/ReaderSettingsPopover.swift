import DaemonClient
import SwiftUI

extension ReaderRootView {
    var settingsPopover: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("阅读设置")
                .font(.headline)

            if vm.viewMode == .webtoon {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("条漫栏宽")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int(round(vm.webtoonMaxWidth))) pt")
                            .font(.caption.monospacedDigit())
                    }
                    Slider(value: $vm.webtoonMaxWidth, in: 500...1400, step: 20)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("翻页方向")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("翻页方向", selection: Binding(
                        get: { vm.direction },
                        set: { vm.setDirection($0) }
                    )) {
                        ForEach(ReadDirection.allCases) { dir in
                            Text(dir.label).tag(dir)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }

                if vm.spread == .double {
                    Toggle("封面单页显示", isOn: Binding(
                        get: { vm.coverOffset },
                        set: { vm.setCoverOffset($0) }
                    ))
                    Toggle("跨页图自动独显", isOn: $vm.autoDetectWideSpread)
                }

                Toggle("自动裁白边", isOn: $vm.autoCropMargins)
            }

            if vm.viewMode == .page {
                VStack(alignment: .leading, spacing: 6) {
                    Text("显示方案")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("显示方案", selection: $vm.displayStyle) {
                        ForEach(ReaderDisplayStyle.allCases) { style in
                            Text(style.label).tag(style)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    Text(vm.displayStyle.summary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("画布背景")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    ForEach(ReaderBgId.allCases) { preset in
                        Button {
                            vm.bgPreset = preset
                        } label: {
                            Circle()
                                .fill(preset.swiftUIColor)
                                .frame(width: 26, height: 26)
                                .overlay(
                                    Circle()
                                        .strokeBorder(
                                            vm.bgPreset == preset ? Color.accentColor : Color.secondary.opacity(0.35),
                                            lineWidth: vm.bgPreset == preset ? 2.5 : 1
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                        .help(preset.label)
                    }
                }
            }

            if vm.viewMode == .page {
                VStack(alignment: .leading, spacing: 6) {
                    Text("窗口缩放")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        Picker("窗口适配", selection: Binding(
                            get: { vm.fitMode },
                            set: { vm.setFitMode($0) }
                        )) {
                            ForEach(FitMode.allCases) { mode in
                                Text(mode.label).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)

                        Button("贴合当前页") {
                            vm.applySmartFitNow(center: true)
                        }
                    }
                }

                HStack {
                    Text("画面缩放 \(Int(round(vm.zoomScale * 100)))%")
                        .font(.caption.monospacedDigit())
                    Spacer()
                    Button {
                        vm.setZoom(vm.zoomScale - 0.25)
                    } label: {
                        Image(systemName: "minus")
                    }
                    .controlSize(.small)

                    Button("100%") { vm.resetZoom() }
                        .controlSize(.small)

                    Button {
                        vm.setZoom(vm.zoomScale + 0.25)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .controlSize(.small)
                }
            }

            Divider()

            HStack {
                Button {
                    showSettingsPopover = false
                    showShortcutsSheet = true
                } label: {
                    Label("快捷键说明 (?)", systemImage: "keyboard")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                Spacer()
            }
        }
        .padding(16)
        .frame(width: 300)
    }

}
