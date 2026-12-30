import DesignSystem
import SwiftUI

struct ReaderThumbnailDrawerView: View {
    @Bindable var vm: ReaderViewModel
    let onSelectPage: (Int) -> Void
    let onClose: () -> Void

    private enum DrawerTab: Hashable {
        case thumbnails
        case bookmarks
        case toc
    }

    @State private var selectedTab: DrawerTab = .thumbnails
    @State private var jumpText = ""

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    private var headerTitle: String {
        switch selectedTab {
        case .thumbnails: return "页面缩略图"
        case .bookmarks: return "书签"
        case .toc: return "目录"
        }
    }

    private var headerCount: String {
        switch selectedTab {
        case .thumbnails: return "\(vm.totalPages) 页"
        case .bookmarks: return "\(vm.bookmarks.count) 个"
        case .toc: return "\(vm.tocItems.count) 章"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(headerTitle)
                    .font(.headline)
                Text(headerCount)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(vm.bgPreset.onDark ? Color.white.opacity(0.70) : .secondary)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(vm.bgPreset.onDark ? Color.white.opacity(0.70) : .secondary)
                }
                .buttonStyle(.plain)
                .help("关闭抽屉 (G)")
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Picker("抽屉分页", selection: $selectedTab) {
                Text("缩略图").tag(DrawerTab.thumbnails)
                Text(vm.bookmarks.isEmpty ? "书签" : "书签 (\(vm.bookmarks.count))").tag(DrawerTab.bookmarks)
                Text(vm.tocItems.isEmpty ? "目录" : "目录 (\(vm.tocItems.count))").tag(DrawerTab.toc)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            if selectedTab == .thumbnails {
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
            }

            Divider()

            switch selectedTab {
            case .thumbnails:
                thumbnailsContent
            case .bookmarks:
                bookmarksContent
            case .toc:
                tocContent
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

    private var thumbnailsContent: some View {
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
                        .overlay(alignment: .topTrailing) {
                            if vm.isBookmarked(idx) {
                                Image(systemName: "bookmark.fill")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(5)
                                    .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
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

    private var bookmarksContent: some View {
        let items = vm.sortedBookmarks
        return Group {
            if items.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "bookmark")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(vm.bgPreset.onDark ? Color.white.opacity(0.45) : .secondary)
                    Text("暂无书签")
                        .font(.callout.weight(.medium))
                    Text("按 ⌘D 或点击顶栏书签按钮收藏当前页")
                        .font(.caption)
                        .foregroundStyle(vm.bgPreset.onDark ? Color.white.opacity(0.65) : .secondary)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(items, id: \.self) { idx in
                            let isCurrent = vm.visibleIndexes.contains(idx)
                            HStack(spacing: 10) {
                                Button {
                                    onSelectPage(idx)
                                } label: {
                                    HStack(spacing: 10) {
                                        Color.clear
                                            .frame(width: 40, height: 54)
                                            .overlay {
                                                if let img = vm.thumbnailImages[idx] {
                                                    Image(nsImage: img)
                                                        .resizable()
                                                        .scaledToFill()
                                                } else {
                                                    ZStack {
                                                        Color.primary.opacity(0.06)
                                                        Image(systemName: "bookmark.fill")
                                                            .font(.caption)
                                                            .foregroundStyle(Color.accentColor.opacity(0.7))
                                                    }
                                                }
                                            }
                                            .clipped()
                                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                    .strokeBorder(
                                                        isCurrent ? Color.accentColor : Color.primary.opacity(0.14),
                                                        lineWidth: isCurrent ? 2 : 0.75
                                                    )
                                            )

                                        VStack(alignment: .leading, spacing: 3) {
                                            Text("第 \(idx + 1) 页")
                                                .font(.callout.monospacedDigit().weight(.medium))
                                            if isCurrent {
                                                Text("当前页")
                                                    .font(.caption2)
                                                    .foregroundStyle(Color.accentColor)
                                            }
                                        }
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    vm.toggleBookmark(page: idx)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(vm.bgPreset.onDark ? Color.white.opacity(0.65) : .secondary)
                                        .frame(width: 28, height: 28)
                                        .contentShape(Circle())
                                        .hoverCapsuleHighlight()
                                }
                                .buttonStyle(.plain)
                                .help("移除书签")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                (isCurrent ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04)),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .onAppear {
                                vm.requestThumbnail(for: idx)
                            }
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private var tocContent: some View {
        let items = vm.tocItems
        let activeId = ReaderTocBuilder.activeItemId(in: items, currentPage: vm.pageIndex)
        return Group {
            if items.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "list.bullet.indent")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(vm.bgPreset.onDark ? Color.white.opacity(0.45) : .secondary)
                    Text("暂无目录")
                        .font(.callout.weight(.medium))
                    Text("PDF 大纲或包含多章节子文件夹的漫画会自动生成目录")
                        .font(.caption)
                        .foregroundStyle(vm.bgPreset.onDark ? Color.white.opacity(0.65) : .secondary)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(items) { item in
                                let isActive = item.id == activeId
                                Button {
                                    onSelectPage(item.pageIndex)
                                } label: {
                                    HStack(spacing: 8) {
                                        if item.level > 0 {
                                            Color.clear
                                                .frame(width: CGFloat(min(item.level, 4)) * 12, height: 1)
                                        }
                                        Text(item.title)
                                            .font(.callout.weight(isActive ? .semibold : .regular))
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        Spacer(minLength: 6)
                                        Text("P.\(item.pageIndex + 1)")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(
                                                isActive
                                                    ? Color.accentColor
                                                    : (vm.bgPreset.onDark ? Color.white.opacity(0.60) : .secondary)
                                            )
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        isActive ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.03),
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(isActive ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(item.id)
                            }
                        }
                        .padding(12)
                    }
                    .onAppear {
                        if let activeId {
                            proxy.scrollTo(activeId, anchor: .center)
                        }
                    }
                }
            }
        }
    }

    private func submitJump() {
        guard let target = ReaderNavigation.parseJumpPage(jumpText, totalPages: vm.totalPages) else { return }
        jumpText = ""
        onSelectPage(target)
    }
}
