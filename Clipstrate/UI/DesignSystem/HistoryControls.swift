import SwiftUI

/// 仅展开筛选行时查询完整来源列表，不在唤出或采集路径扫描历史。
struct HistoryFilterBar: View {
    @Binding var filter: HistoryFilter
    let store: HistoryStore?
    let close: () -> Void
    @State private var sources: [String] = []

    var body: some View {
        HStack(spacing: 10) {
            Picker("类型", selection: $filter.category) {
                ForEach(HistoryFilter.Category.allCases, id: \.self) { category in
                    Text(category.label).tag(category)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()

            Picker("来源", selection: $filter.source) {
                Text("全部来源").tag(String?.none)
                ForEach(sources, id: \.self) { source in
                    Text(source).tag(Optional(source))
                }
            }
            .labelsHidden()
            .frame(width: 132)
            .help("按来源 App 筛选")

            Button(action: close) {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("清除筛选")
        }
        .controlSize(.small)
        .task {
            let names = try? await store?.sources()
            guard !Task.isCancelled else { return }
            sources = names ?? []
        }
    }
}

private extension HistoryFilter.Category {
    var label: String {
        switch self {
        case .all: "全部"
        case .text: "文本"
        case .link: "链接"
        case .image: "图片"
        case .file: "文件"
        }
    }
}

/// 只有显示时才算相对时间，无逐卡定时器。重复复制按最近一次使用时间计算。
enum ClipTime {
    static func relative(_ millis: Int64, now: Int64 = HistoryStore.nowMillis()) -> String {
        let seconds = max(0, now / 1000 - millis / 1000)
        switch seconds {
        case ..<60: return "刚刚"
        case ..<3600: return "\(seconds / 60) 分钟前"
        case ..<86400: return "\(seconds / 3600) 小时前"
        case ..<604800: return "\(seconds / 86400) 天前"
        default: return Date(timeIntervalSince1970: Double(millis) / 1000)
            .formatted(date: .abbreviated, time: .omitted)
        }
    }
}

/// 仅用于卡片的短摘要。正文不含查询词时仍可由标签或来源命中。
enum SearchHighlight {
    static func text(_ value: String, query: String) -> Text {
        guard !query.isEmpty else { return Text(verbatim: value) }
        return Text(marked(value, query: query))
    }

    static func marked(_ value: String, query: String) -> AttributedString {
        var result = AttributedString()
        var rest = value[...]
        guard !query.isEmpty else { return AttributedString(value) }
        while let hit = rest.range(of: query, options: .caseInsensitive), !hit.isEmpty {
            result += AttributedString(rest[..<hit.lowerBound])
            var match = AttributedString(rest[hit])
            match.backgroundColor = Color.yellow.opacity(0.8)
            match.foregroundColor = Color.black
            result += match
            rest = rest[hit.upperBound...]
        }
        result += AttributedString(rest)
        return result
    }
}

/// 文字和图标共用一个命中区。实色衬底在明暗壁纸上都可读，不再叠玻璃采样。
struct PreviewButton: View {
    static let width: CGFloat = 58
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 4) {
                Image(systemName: "eye")
                Text("预览")
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: Self.width, height: 22)
            .background(.black.opacity(0.68), in: Capsule())
            .padding(6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("快速预览")
        .help("快速预览 (⌘Y)")
    }
}
