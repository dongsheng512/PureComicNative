import DesignSystem
import SwiftUI

struct ReaderThumbnailDrawerView: View {
    @Bindable var vm: ReaderViewModel
    let onSelectPage: (Int) -> Void
    let onClose: () -> Void

    @State private var jumpText = ""

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("页面缩略图")
                    .font(.headline)
                Text("\(vm.totalPages) 页")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(vm.bgPreset.onDark ? Color.white.opacity(0.70) : .secondary)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(vm.bgPreset.onDark ? Color.white.opacity(0.70) : .secondary)
                }
                .buttonStyle(.plain)
                .help("关闭缩略图 (G)")
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 10)

            HStack(spacing: 6) {
                TextField("跳至页码 (1–\(max(1, vm.totalPages)))", text: $jumpText)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospacedDigit())
                    .onSubmit(submitJump)

                Button("跳转", action: submitJump)
                    .controlSize(.small)
                    .disabled(ReaderNavigation.parseJumpPage(jumpText, totalPages: vm.totalPages) == nil)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(0..<vm.totalPages, id: \.self) { idx in
                            let isCurrent = vm.visibleIndexes.contains(idx)
                            Button {
                                onSelectPage(idx)
                            } label: {
                                ZStack(alignment: .bottomTrailing) {
                                    Color.clear
                                        .aspectRatio(5.0 / 7.0, contentMode: .fit)
                                        .overlay {
                                            if let img = vm.thumbnailImages[idx] {
                                                Image(nsImage: img)
                                                    .resizable()
                                                    .scaledToFill()
                                            } else {
                                                ZStack {
                                                    Color.primary.opacity(0.06)
                                                    ProgressView()
                                                        .controlSize(.small)
                                                }
                                            }
                                        }
                                        .clipped()
                                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                .strokeBorder(
                                                    isCurrent ? Color.accentColor : Color.primary.opacity(0.12),
                                                    lineWidth: isCurrent ? 2.5 : 0.75
                                                )
                                        )

                                    Text("\(idx + 1)")
                                        .font(.caption2.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            isCurrent ? Color.accentColor : Color.black.opacity(0.62),
                                            in: Capsule()
                                        )
                                        .padding(5)
                                }
                            }
                            .buttonStyle(.plain)
                            .id(idx)
                            .onAppear {
                                vm.requestThumbnail(for: idx)
                            }
                        }
                    }
                    .padding(12)
                }
                .onAppear {
                    if vm.totalPages > 0 {
                        proxy.scrollTo(vm.pageIndex, anchor: .center)
                    }
                }
            }
        }
        .frame(width: 316)
        .foregroundStyle(vm.bgPreset.hudForeground)
        .adaptiveGlass(
            interactive: false,
            tint: vm.bgPreset.onDark ? Color.black.opacity(0.62) : Color.white.opacity(0.75),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(vm.bgPreset.onDark ? Color.white.opacity(0.14) : Color.black.opacity(0.09), lineWidth: 0.75)
        )
        .environment(\.colorScheme, vm.bgPreset.onDark ? .dark : .light)
        .adaptiveGlassFallbackShadow(color: .black.opacity(0.24), radius: 20, y: 6)
    }

    private func submitJump() {
        guard let target = ReaderNavigation.parseJumpPage(jumpText, totalPages: vm.totalPages) else { return }
        jumpText = ""
        onSelectPage(target)
    }
}
