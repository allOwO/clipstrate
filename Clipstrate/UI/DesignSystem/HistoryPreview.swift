import AppKit
import ImageIO
import SwiftUI

/// 大图仅在预览期间存活，直接从文件 URL 降采样，不加载原始 Data 或全尺寸 NSImage。
enum PreviewAsset {
    static let pixelLimit = 1600

    static func firstHit(in value: String, query: String) async -> NSRange? {
        guard !query.isEmpty, !Task.isCancelled,
              let hit = value.range(of: query, options: .caseInsensitive) else { return nil }
        return NSRange(hit, in: value)
    }

    static func image(at url: URL) async -> CGImage? {
        guard !Task.isCancelled,
              let source = CGImageSourceCreateWithURL(url as CFURL, [
                kCGImageSourceShouldCache: false
              ] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelLimit,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }
}

struct HistoryPreview: View {
    let item: ClipItem
    let query: String
    let store: HistoryStore?
    let blobs: BlobStore?
    let actionTitle: String
    let activate: () -> Void
    let move: ((Int) -> Void)?
    let close: () -> Void

    @State private var text: String?
    @State private var firstHit: NSRange?
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Button(action: close) {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 17))
                }
                .buttonStyle(.plain)
                .help("关闭预览 (esc)")
                if let move {
                    Button { move(-1) } label: { Image(systemName: "chevron.left") }
                        .help("上一条")
                    Button { move(1) } label: { Image(systemName: "chevron.right") }
                        .help("下一条")
                }
                Text("快速预览").font(.headline)
                if let name = item.appName { Text(name).lineLimit(1).foregroundStyle(.secondary) }
                Spacer()
                Text(ClipTime.relative(item.lastUsedAt)).font(.caption).foregroundStyle(.secondary)
                Button(actionTitle, action: activate).controlSize(.small)
            }
            Divider()
            Group {
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                } else if let text {
                    SelectablePreviewText(value: text, hit: firstHit)
                } else if failed {
                    Text("内容不可用").foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(16)
        .task(id: item.contentHash) {
            // 连续按方向键快速浏览时，略过尚未开始的中间项。
            if item.kind == .image {
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled else { return }
            }
            switch item.kind {
            case .text:
                let full: String?
                if let id = item.id, let store {
                    full = try? await store.fullText(id: id)
                } else {
                    full = item.plainText
                }
                if let full { await display(full) }
            case .file:
                if let paths = item.fileURLs?.joined(separator: "\n") ?? item.label {
                    await display(paths)
                }
            case .image:
                if let blobs, let path = item.blobPath {
                    let photo = await PreviewAsset.image(at: blobs.blobURL(path))
                    guard !Task.isCancelled else { return }
                    image = photo
                }
                if image == nil, let blobs, let path = item.thumbPath {
                    let thumb = await CardAssetLoader.shared.thumbnail(named: path, store: blobs)
                    guard !Task.isCancelled else { return }
                    image = thumb
                }
            }
            if !Task.isCancelled { failed = image == nil && text == nil }
        }
        .onDisappear {
            text = nil
            image = nil
        }
    }

    private func display(_ value: String) async {
        let hit = await PreviewAsset.firstHit(in: value, query: query)
        guard !Task.isCancelled else { return }
        firstHit = hit
        text = value
    }
}

/// 使用 TextKit 按需排版，长文本保持可选中、可滚动，避免 SwiftUI Text 测量全文高度。
private struct SelectablePreviewText: NSViewRepresentable {
    let value: String
    let hit: NSRange?

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        if let view = scroll.documentView as? NSTextView {
            view.drawsBackground = false
            view.isRichText = false
            view.allowsUndo = false
            view.isEditable = false
            view.isSelectable = true
            view.font = .systemFont(ofSize: 14)
            view.layoutManager?.allowsNonContiguousLayout = true
            view.string = value
            if let hit {
                view.layoutManager?.addTemporaryAttribute(
                    .backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.46),
                    forCharacterRange: hit
                )
                // 初次 makeNSView 时文档宽度尚未确定，等宿主布局后再定位。
                DispatchQueue.main.async { [weak view] in
                    guard let view, view.window != nil, NSMaxRange(hit) <= (view.string as NSString).length else { return }
                    view.scrollRangeToVisible(hit)
                }
            }
        }
        return scroll
    }

    // SwiftUI 可能暂存拆下的 AppKit 宿主。立即断开文档并释放其文本存储。
    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
        guard let view = scroll.documentView as? NSTextView else { return }
        if view.window?.firstResponder === view { view.window?.makeFirstResponder(nil) }
        scroll.documentView = nil
        view.string = ""
    }

    // 预览按 contentHash 标识，切换条目即释放旧视图。
    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}
