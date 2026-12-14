import SwiftUI

/// Popover 主界面（01 §5）：头部 App 名 + 常驻搜索框；中部横向卡片流（懒加载分页）；
/// 底部统计 + 设置/关于。玻璃自绘、无箭头（02 §6）。点击条目 = 复制到剪贴板顶部。
struct PopoverView: View {
    @ObservedObject var model: PopoverModel
    let blobStore: BlobStore?
    var onSettings: () -> Void = {}
    var onAbout: () -> Void = {}

    static let width: CGFloat = 620
    static let height: CGFloat = 300

    @FocusState private var searchFocused: Bool

    var body: some View {
        ZStack {
            let browsing = model.previewItem == nil && model.clearState == .idle
            VStack(spacing: 0) {
                header
                if model.showsFilters {
                    HistoryFilterBar(
                        filter: Binding(get: { model.filter }, set: { model.setFilter($0) }),
                        store: model.historyStore, close: { model.toggleFilters() }
                    )
                    .padding(.bottom, 6)
                }
                Divider()
                cardFlow
                Divider()
                footer
            }
            .opacity(browsing ? 1 : 0)
            .allowsHitTesting(browsing)
            .disabled(!browsing)
            .accessibilityHidden(!browsing)
            .onChange(of: browsing, initial: true) { _, active in searchFocused = active }

            if let item = model.previewItem {
                HistoryPreview(item: item, query: model.resultQuery, store: model.historyStore, blobs: blobStore,
                               actionTitle: "复制", activate: { model.copy(item) },
                               move: model.items.count > 1 ? { model.movePreview(by: $0) } : nil,
                               close: { model.togglePreview() })
                    .id(item.contentHash)
            } else if model.clearState != .idle {
                clearConfirmation
            }
        }
        .frame(width: Self.width, height: Self.height)
        .glassSurface(cornerRadius: 18)
    }

    @ViewBuilder
    private var clearConfirmation: some View {
        switch model.clearState {
        case .confirming:
            VStack(spacing: 12) {
                Image(systemName: "trash").font(.title).foregroundStyle(.secondary)
                Text("清空全部本地历史？").font(.headline)
                Text("包含置顶和堆栈中的记录，忽略当前筛选。此操作无法撤销。\n系统剪贴板、原文件和已有备份不受影响。")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                HStack(spacing: 14) {
                    Button("取消") { model.cancelTransientUI() }
                    Button("确认清理", role: .destructive) {
                        Task { [weak model] in await model?.confirmClear() }
                    }
                }
                .padding(.top, 6)
            }
        case .clearing:
            ProgressView("正在清理…")
        case .failed:
            VStack {
                Text("清理失败，请稍后重试。")
                Button("返回") { model.cancelTransientUI() }
            }
        case .idle:
            EmptyView()
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("Clipstrate").font(.headline)
            Spacer()
            Button(action: { model.toggleFilters() }) {
                Label("筛选", systemImage: model.showsFilters
                    ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
            }
            .buttonStyle(.plain)
            .foregroundStyle(model.showsFilters ? Color.accentColor : Color.secondary)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                TextField("搜索", text: Binding(get: { model.query }, set: {
                    model.query = $0
                    model.queryDidChange()
                }))
                    .textFieldStyle(.plain)
                    .frame(width: 220)
                    .focused($searchFocused)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.primary.opacity(0.06), in: Capsule())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var cardFlow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: DS.Metrics.cardSpacing) {
                ForEach(model.items.enumerated(), id: \.element.contentHash) { index, item in
                    Button(action: { model.copy(item) }) {
                        PopoverCard(item: item, blobStore: blobStore, query: model.resultQuery)
                    }
                    .buttonStyle(.plain)
                    .overlay(alignment: .topTrailing) {
                        PreviewButton { model.togglePreview(item) }
                    }
                    .onHover { entered in
                        if entered { model.hoveredHash = item.contentHash }
                        else if model.hoveredHash == item.contentHash { model.hoveredHash = nil }
                    }
                    .onAppear {
                        if index >= model.items.count - 3 {
                            Task { [weak model] in await model?.loadNextPage() }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, model.showsFilters ? 4 : 12)
        }
        .id(model.resultsID)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if model.items.isEmpty {
                Text(model.query.isEmpty && !model.filter.isActive ? "暂无历史" : "无匹配")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text("共 \(model.totalCount) 条 · \(byteText)")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            FooterButton(title: "全部清理", systemImage: "trash", action: { model.requestClear() })
                .disabled(model.totalCount == 0 || blobStore == nil)
            Divider().frame(height: 12)
            FooterButton(title: "设置", systemImage: "gearshape", action: onSettings)
            FooterButton(title: "关于", systemImage: "info.circle", action: onAbout)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var byteText: String {
        ByteCountFormatter.string(fromByteCount: model.totalBytes, countStyle: .file)
    }
}

/// 底部工具按钮：图标与文字贴近成一体，整块（含内边距）可点击；
/// 悬停时给淡灰圆角高亮，贴近 macOS 原生条目观感。
private struct FooterButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                Text(title)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.10 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct PopoverCard: View {
    let item: ClipItem
    let blobStore: BlobStore?

    let query: String
    @State private var thumbnail: CGImage?

    var body: some View {
        let presentation = ClipCardPresentation(item: item)
        return VStack(alignment: .leading, spacing: 5) {
            Text(presentation.typeLabel)
                .font(DS.Typography.cardTypeLabel)
                .foregroundStyle(.secondary)
                .frame(height: 16)
                .padding(.trailing, PreviewButton.width + 2)
            content(presentation)
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                if let source = presentation.sourceName {
                    SearchHighlight.text(source, query: query)
                }
                Spacer(minLength: 0)
                Text(ClipTime.relative(item.lastUsedAt)).fixedSize()
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .padding(10)
        .frame(width: 150, height: 150, alignment: .topLeading)
        .glassSurface(cornerRadius: DS.Metrics.cardCornerRadius)
        .contentShape(Rectangle())
        .task(id: item.thumbPath) {
            guard item.kind == .image, let name = item.thumbPath, let blobStore else { return }
            thumbnail = await CardAssetLoader.shared.thumbnail(named: name, store: blobStore)
        }
    }

    @ViewBuilder
    private func content(_ presentation: ClipCardPresentation) -> some View {
        switch item.kind {
        case .text:
            SearchHighlight.text(item.searchExcerpt ?? presentation.body, query: query)
                .font(DS.Typography.cardBody)
                .lineLimit(4)
        case .image:
            if !query.isEmpty {
                SearchHighlight.text(presentation.body, query: query).font(.caption).lineLimit(1)
            }
            if let thumbnail {
                Image(decorative: thumbnail, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: query.isEmpty ? 84 : 62)
            } else {
                Image(systemName: presentation.symbolName)
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(.secondary)
            }
        case .file:
            SearchHighlight.text(item.searchExcerpt ?? presentation.body, query: query)
                .font(DS.Typography.cardBody)
                .lineLimit(3)
        }
    }
}
