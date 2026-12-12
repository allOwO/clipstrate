import AppKit
import SwiftUI
import XCTest
@testable import Clipstrate

@MainActor
final class SummonPanelSearchTests: XCTestCase {
    private var tempDir: URL!
    private var store: HistoryStore!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClipstrateSearch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = try HistoryStore(path: tempDir.appendingPathComponent("history.sqlite").path)
    }

    override func tearDownWithError() throws {
        store = nil
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func text(_ s: String, _ hash: String) -> ClipItem {
        ClipItem(kind: .text, plainText: s, contentHash: hash)
    }

    func testTypingEntersSearchState() {
        let model = SummonPanelModel(historyStore: store)
        model.appendSearchCharacter("a")
        XCTAssertEqual(model.searchQuery, "a")
        XCTAssertTrue(model.isSearching)
    }

    func testBareDigitAppendsToQueryWhenSearching() {
        // 设计：裸数字经搜索输入路径（appendSearchCharacter）并入查询；
        // `.digit` 命令只在按下数字修饰键（默认 ⌘）时产生，语义恒为“快速粘贴第 N 条”。
        let model = SummonPanelModel(historyStore: store)
        model.appendSearchCharacter("a")
        model.appendSearchCharacter("3")
        XCTAssertEqual(model.searchQuery, "a3", "搜索态裸数字并入查询")
    }

    func testBareDigitPastesWhenQueryEmpty() {
        var pasted: [String] = []
        let model = SummonPanelModel(
            historyStore: store,
            pasteHandler: { item, _, source in pasted.append("\(item.contentHash):\(source)") },
            initialItems: [text("only", "h1")]
        )
        _ = model.handle(.digit(1))
        XCTAssertEqual(pasted, ["h1:press"], "空查询时数字直贴（press 语义）")
    }

    func testEscExitsSearchThenRequestsClose() {
        let model = SummonPanelModel(historyStore: store)
        model.beginIMEInput()
        model.appendSearchCharacter("a")
        XCTAssertTrue(model.handle(.escape), "第一次 esc 清空搜索")
        XCTAssertFalse(model.isSearching)
        XCTAssertTrue(model.imeInputActive, "清空查询后输入客户端保持就绪")
        XCTAssertEqual(model.searchQuery, "")
        XCTAssertFalse(model.handle(.escape), "第二次 esc 请求关闭")
    }

    func testDeleteRemovesTrailingCharacter() {
        let model = SummonPanelModel(historyStore: store)
        model.appendSearchCharacter("a")
        model.appendSearchCharacter("b")
        XCTAssertTrue(model.deleteSearchCharacter())
        XCTAssertEqual(model.searchQuery, "a")
    }

    func testBeginIMEReadiesInputWithoutShowingEmptySearch() {
        let model = SummonPanelModel(historyStore: store)
        var requestCount = 0
        model.onIMEInputRequested = { requestCount += 1 }
        XCTAssertFalse(model.isSearching)
        model.beginIMEInput()
        XCTAssertTrue(model.imeInputActive)
        XCTAssertFalse(model.isSearching, "空查询不显示搜索胶囊")
        XCTAssertEqual(requestCount, 1, "进入输入法态时请求 Controller 激活并置 key")

        model.beginIMEInput()
        XCTAssertEqual(requestCount, 1, "已在输入法态时不重复激活窗口")
    }

    func testHiddenInputAcceptsDirectChineseTextBeforeCapsuleAppears() async throws {
        let model = SummonPanelModel(historyStore: nil)
        let panel = SummonPanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 320),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentView = NSHostingView(rootView: SummonPanelView(model: model))
        panel.orderFront(nil)
        panel.makeKey()
        defer { panel.orderOut(nil) }

        model.beginIMEInput()
        for _ in 0..<10 where !(panel.firstResponder is NSTextView) {
            try await Task.sleep(for: .milliseconds(10))
        }

        guard let fieldEditor = panel.firstResponder as? NSTextView else {
            return XCTFail("面板显示后，隐藏 TextField 必须立即成为输入法的 first responder")
        }
        fieldEditor.insertText("中文", replacementRange: NSRange(location: NSNotFound, length: 0))
        for _ in 0..<10 where model.searchQuery != "中文" {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(model.searchQuery, "中文", "无需先按 / 即可把中文提交到查询")
        XCTAssertTrue(model.isSearching)

        // 模型改写查询后须同步输入法的 field editor（用删字符验证；数字键已改为快贴语义）。
        _ = model.deleteSearchCharacter()
        for _ in 0..<10 where fieldEditor.string != "中" {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(fieldEditor.string, "中", "面板删字符后 field editor 同步")

        model.exitSearch()
        for _ in 0..<10 where !fieldEditor.string.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        fieldEditor.insertText("新", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(model.searchQuery, "新", "清空查询后继续输入不得带回旧文本")
    }

    func testTypingFiltersItems() async throws {
        _ = try await store.upsert(text("这是一个验证码 8823", "h1"), at: 100)
        _ = try await store.upsert(text("完全无关的内容", "h2"), at: 200)

        let model = SummonPanelModel(historyStore: store)
        for character in "验证码" { model.appendSearchCharacter(character) }
        try await Task.sleep(for: .milliseconds(220)) // 越过 100ms 防抖

        XCTAssertEqual(model.items.map(\.contentHash), ["h1"], "打字实时过滤")
        XCTAssertEqual(model.matchCount, 1)
    }
}

extension SummonPanelSearchTests {
    func testFilterCombinesWithQueryAndPreviewRestoresFocus() async throws {
        try await store.upsert(text("无关", "h1"))
        try await store.upsert(text("一条链接 https://example.com/path", "h2"))
        try await store.upsert(text("一条记录", "h3"))
        let model = SummonPanelModel(historyStore: store)
        defer { model.tearDown() }
        model.beginPresentation()
        model.beginIMEInput()
        model.toggleFilters()
        model.setFilter(HistoryFilter(category: .link))
        model.setSearchQuery("一条")
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(model.items.map(\.contentHash), ["h2"])
        XCTAssertTrue(model.handle(.togglePreview))
        XCTAssertEqual(model.previewItem?.contentHash, "h2")
        XCTAssertFalse(model.imeInputActive)
        XCTAssertTrue(model.handle(.escape))
        XCTAssertTrue(model.imeInputActive)
        XCTAssertEqual(model.searchQuery, "一条")
        XCTAssertTrue(model.handle(.escape))
        XCTAssertFalse(model.showsFilters)
        XCTAssertFalse(model.filter.isActive)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(model.items.count, 3)
    }

    func testPreviewKeyboardAndLifecycle() {
        XCTAssertEqual(SummonKeyMap.command(keyCode: 16, option: false, command: true, digitModifier: .cmd), .togglePreview)
        XCTAssertNil(SummonKeyMap.command(keyCode: 16, option: false, command: false, digitModifier: .cmd))
        let model = SummonPanelModel(historyStore: nil, initialItems: [text("A", "a"), text("B", "b")])
        model.beginPresentation()
        model.handle(.togglePreview)
        model.handle(.moveRight)
        XCTAssertEqual(model.previewItem?.plainText, "B")
        model.handle(.togglePreview)
        XCTAssertNil(model.previewItem)
        XCTAssertEqual(model.selectedIndex, 1)
        model.handle(.togglePreview)
        model.endPresentation()
        XCTAssertNil(model.previewItem)
        XCTAssertFalse(model.hasOverlay)
    }

    func testHighlightAndTime() {
        let marked = SearchHighlight.marked("中文 abc 🏝️ AbC", query: "ABC")
        XCTAssertEqual(String(marked.characters), "中文 abc 🏝️ AbC")
        XCTAssertEqual(marked.runs.filter { $0.backgroundColor != nil }.count, 2)
        XCTAssertEqual(ClipTime.relative(0, now: 10_000), "刚刚")
        XCTAssertEqual(ClipTime.relative(0, now: 181_000), "3 分钟前")
        XCTAssertEqual(ClipTime.relative(0, now: 7_201_000), "2 小时前")
    }
}

extension SummonPanelSearchTests {
    func testRepeatedFullPreviewReleasesTextView() async throws {
        let long = String(repeating: "搜索与预览测试 text\n", count: 12000) + "最后一行"
        try await store.upsert(text(long, "long"))
        let page = try await store.page()
        let model = SummonPanelModel(historyStore: store, initialItems: page)
        let panel = SummonPanel(contentRect: NSRect(x: 40, y: 80, width: 800, height: 460),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = SummonPanelView(model: model).makeHostingView()
        model.beginPresentation()
        panel.orderFrontForPresentation()
        defer { panel.orderOut(nil); model.tearDown() }

        func findPreview(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, !text.isEditable { return text }
            for child in view.subviews {
                if let text = findPreview(child) { return text }
            }
            return nil
        }
        func footprint() -> Int {
            var info = task_vm_info()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return result == KERN_SUCCESS ? Int(info.phys_footprint / 1024) : -1
        }
        try await Task.sleep(for: .milliseconds(420))
        let start = footprint()
        var peak = start
        var samples: [Int] = []
        weak var previous: NSTextView?
        for _ in 0..<6 {
            model.handle(.togglePreview)
            for _ in 0..<60 where findPreview(panel.contentView!) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            weak var view: NSTextView?
            autoreleasepool {
                view = findPreview(panel.contentView!)
                XCTAssertEqual(view?.string.count, long.count)
                XCTAssertTrue(view?.string.hasSuffix("最后一行") == true)
            }
            peak = max(peak, footprint())
            model.handle(.escape)
            try await Task.sleep(for: .milliseconds(300))
            // AppKit 可能持有最后一个已拆下的空视图，全文必须立即释放，旧宿主不能累积。
            XCTAssertNil(view?.window)
            XCTAssertEqual(view?.string.count ?? 0, 0)
            XCTAssertNil(previous)
            previous = view
            XCTAssertEqual(model.items.first?.plainText?.count, HistoryStore.previewTextLength)
            samples.append(footprint())
        }
        print("[preview KiB] baseline=\(start) peak=\(peak) closed=\(samples)")
    }
}
