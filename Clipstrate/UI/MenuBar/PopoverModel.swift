import SwiftUI

/// 菜单栏面板。查询、分页、关闭与清理共用 revision，未完成的旧请求不能写回新列表。
@MainActor
final class PopoverModel: ObservableObject {
    enum ClearState { case idle, confirming, clearing, failed }

    @Published private(set) var items: [ClipItem] = []
    @Published private(set) var query = ""
    @Published private(set) var resultQuery = ""
    @Published private(set) var filter = HistoryFilter()
    @Published private(set) var showsFilters = false
    @Published private(set) var previewItem: ClipItem?
    @Published private(set) var clearState = ClearState.idle
    @Published private(set) var totalCount = 0
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var isLoadingPage = false
    @Published private(set) var resultsID = 0

    var onCopy: ((ClipItem) -> Void)?
    var onCleared: ((Int64) -> Void)?
    var hoveredHash: String?
    let historyStore: HistoryStore?
    let blobs: BlobStore?

    private let pageSize = 50
    private var revision = 0
    private var canPaginate = false
    private var searchTask: Task<Void, Never>?

    init(historyStore: HistoryStore?, blobs: BlobStore? = nil) {
        self.historyStore = historyStore
        self.blobs = blobs
    }

    private func invalidateRequests() {
        revision &+= 1
        searchTask?.cancel()
        searchTask = nil
        isLoadingPage = false
        canPaginate = false
        hoveredHash = nil
    }

    func reload() async {
        guard clearState != .clearing else { return }
        query = ""
        showsFilters = false
        filter = HistoryFilter()
        previewItem = nil
        clearState = .idle
        await loadFirstPage()
        await refreshStats()
    }

    func loadFirstPage() async {
        invalidateRequests()
        await performSearch()
    }

    func loadNextPage() async {
        guard let historyStore, canPaginate, !isLoadingPage, let last = items.last else { return }
        let request = revision
        isLoadingPage = true
        let next = (try? await historyStore.search(query, filter: filter, after: last, limit: pageSize)) ?? []
        guard request == revision else { return }
        let ids = Set(items.map(\.contentHash))
        items.append(contentsOf: next.filter { !ids.contains($0.contentHash) })
        canPaginate = next.count == pageSize
        isLoadingPage = false
    }

    func toggleFilters() {
        showsFilters.toggle()
        if !showsFilters { setFilter(HistoryFilter()) }
    }

    func setFilter(_ value: HistoryFilter) {
        guard value != filter else { return }
        filter = value
        queryDidChange()
    }

    func setQuery(_ value: String) {
        // 搜索框获得或恢复焦点时可能原样写回。此时保留分页游标和在途请求。
        guard value != query else { return }
        query = value
        queryDidChange()
    }

    private func queryDidChange() {
        invalidateRequests()
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            await self?.performSearch()
        }
    }

    func performSearch() async {
        guard let historyStore, clearState != .clearing else { return }
        let request = revision
        let q = query
        let results = (try? await historyStore.search(q, filter: filter, limit: pageSize)) ?? []
        guard !Task.isCancelled, request == revision, q == query else { return }
        items = results
        resultQuery = q.trimmingCharacters(in: .whitespacesAndNewlines)
        canPaginate = results.count == pageSize
        resultsID &+= 1
    }

    func refreshStats() async {
        guard let historyStore else { return }
        let count = (try? await historyStore.count()) ?? 0
        let bytes = (try? await historyStore.totalByteSize()) ?? 0
        guard !Task.isCancelled, clearState != .clearing else { return }
        totalCount = count
        totalBytes = bytes
    }

    func togglePreview(_ item: ClipItem? = nil) {
        guard clearState == .idle else { return }
        if previewItem != nil {
            previewItem = nil
        } else {
            previewItem = item ?? items.first { $0.contentHash == hoveredHash } ?? items.first
        }
    }

    func movePreview(by delta: Int) {
        guard let previewItem, let index = items.firstIndex(where: { $0.contentHash == previewItem.contentHash })
        else { return }
        let next = (index + delta + items.count) % items.count
        self.previewItem = items[next]
        if next >= items.count - 3 {
            Task { [weak self] in await self?.loadNextPage() }
        }
    }

    func copy(_ item: ClipItem) {
        guard clearState == .idle else { return }
        onCopy?(item)
    }

    func requestClear() {
        guard clearState == .idle, totalCount > 0, blobs != nil else { return }
        previewItem = nil
        clearState = .confirming
    }

    @discardableResult
    func cancelTransientUI() -> Bool {
        if previewItem != nil { previewItem = nil; return true }
        if clearState == .clearing { return true }
        if clearState != .idle { clearState = .idle; return true }
        return false
    }

    /// 确认针对全库，与当前关键词和筛选无关。已确认的清理不随窗口收起中断。
    func confirmClear() async {
        guard clearState == .confirming, let historyStore, let blobs else { return }
        clearState = .clearing
        invalidateRequests()
        do {
            let lastID = try await historyStore.clearHistory(blobs: blobs)
            items = []
            totalCount = 0
            totalBytes = 0
            onCleared?(lastID)
            clearState = .idle
            await reload()
        } catch {
            Log.menuBar.error("清理历史失败：\(String(describing: error), privacy: .private)")
            clearState = .failed
        }
    }

    func tearDown() {
        invalidateRequests()
        previewItem = nil
        items = []
        onCopy = nil
        onCleared = nil
    }

    func trimToFirstPage() {
        invalidateRequests()
        cancelTransientUI()
        if items.count > pageSize { items = Array(items.prefix(pageSize)) }
    }
}
