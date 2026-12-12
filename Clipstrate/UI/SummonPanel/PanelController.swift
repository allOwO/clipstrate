import AppKit
import SwiftUI

/// 唤出面板的唯一持有者与控制器（02 §6、01 §3.1）。启动即创建并常驻隐藏（预热），
/// 唤出仅定位 + orderFrontRegardless + makeKey（不激活 App、不抢焦点）。
/// esc / 点击面板外 / 失焦 / 再按 ⌥V 关闭。键盘两层焦点属 T1.4，本任务只处理 esc。
@MainActor
final class PanelController: NSObject, NSWindowDelegate {
    private let panel: SummonPanel
    private let model: SummonPanelModel
    private var localKeyMonitor: Any?
    private var globalClickMonitor: Any?
    /// 淡出代际：被打断的旧淡出完成回调仍会按原时长触发，靠代际比对丢弃。
    private var fadeOutGeneration = 0
    private var placementAnchor: CGRect?
    /// 唤出前的前台 App：面板为支持直接输入法会激活本 App、抢走对方焦点，
    /// 粘贴前需把它重新激活，合成的 ⌘V 才会落回用户原来的输入框。
    private var previousApp: NSRunningApplication?
    private(set) var isVisible = false
    /// 启动预热帧是否已渲染过（见 prewarmRender）。只跑一次。
    private(set) var isPrewarmed = false

    override convenience init() {
        self.init(historyStore: nil, blobStore: nil, chopOverlayBuilder: nil)
    }

    init(historyStore: HistoryStore?, blobStore: BlobStore? = nil, chopOverlayBuilder: ChopOverlayBuilder?) {
        model = SummonPanelModel(
            historyStore: historyStore,
            blobStore: blobStore,
            overlayBuilder: chopOverlayBuilder
        )
        let initialSize = SummonPanelLayout.panelSize(
            itemCount: 0,
            availableWidth: NSScreen.main?.visibleFrame.width ?? SummonPanelLayout.minimumPanelWidth
        )
        panel = SummonPanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()

        panel.level = .floating
        panel.isMovable = false
        panel.isReleasedWhenClosed = false          // 复用不重建（零泄露清单）
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false                      // 玻璃自带阴影
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.delegate = self
        panel.contentView = SummonPanelView(model: model).makeHostingView()
        model.onLayoutChange = { [weak self] in self?.updateLayout() }
        model.onIMEInputRequested = { [weak self] in self?.activateIMEInput() }
        model.onRequestClose = { [weak self] in self?.hide() }
        // 预热：读首批快照，落地后再离屏渲染一帧（见 prewarmRender）。
        model.prewarm { [weak self] in self?.prewarmRender() }
        panel.orderOut(nil)
    }

    /// 真·预热：把面板全透明、不可点地 order-in 一帧，逼 SwiftUI 建视图树、Core Animation
    /// 建图层、Liquid Glass 完成首次背景采样，然后立刻收起。
    ///
    /// 此前这里只有一句 `panel.orderOut(nil)`——对一个从未 order-in 过的窗口是空操作，
    /// 于是「首帧」的全部成本都落在用户按下 ⌥V 的那一次 `orderFrontRegardless()` 上，
    /// 表现为「冷启后第一次唤出卡，之后丝滑」。实测（SummonPanelFirstShowDiagTests）
    /// 同一面板首帧 16.8ms、后续 0.3–0.5ms；预热后首次唤出降到 4.1ms。真机上还要叠
    /// 玻璃在 WindowServer 侧的首次合成，只会更贵。
    ///
    /// 不挪到屏外做：离屏窗口的合成器工作量不完整，玻璃采样预热不到。alpha 0 + 忽略鼠标
    /// 这一帧用户既看不见也点不到。第 0 代卡片直接落位，唤出时复用预热的视图，
    /// 只由新的 presentationEpoch 触发入场变换。
    private func prewarmRender() {
        guard !isPrewarmed else { return }
        isPrewarmed = true
        // 用户抢在预热之前就按了 ⌥V：首帧已经由 show() 付掉，不必再渲染一帧。
        guard !isVisible else { return }
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        CATransaction.flush()
        panel.orderOut(nil)
        panel.ignoresMouseEvents = false
        panel.alphaValue = 1
    }

    func toggle() { isVisible ? hide() : show() }

    func show() {
        guard !isVisible else { return }
        cancelFadeOut()
        let signpost = Log.signposter.beginInterval("summon.show")
        defer { Log.signposter.endInterval("summon.show", signpost) }

        // 先记住当前前台 App（此刻尚未激活本 App），供粘贴后恢复焦点用。
        if let front = NSWorkspace.shared.frontmostApplication, front != .current {
            previousApp = front
        }

        model.beginPresentation()
        placementAnchor = SelectionGrabber.caretRect()
            ?? CGRect(origin: NSEvent.mouseLocation, size: .zero)
        updateLayout()
        panel.orderFrontForPresentation()
        panel.makeKey()                              // 接收键盘但不激活 App
        installMonitors()
        isVisible = true
        model.beginIMEInput()                        // 中英文均可直接键入，无需先按 `/`
        Log.panel.info("summon panel shown")
    }

    func hide() {
        guard isVisible else { return }
        removeMonitors()
        isVisible = false
        model.endPresentation()
        // 窗口级 alpha 淡出，orderOut 挂在完成回调上：
        // 1) 定时 orderOut 与 SwiftUI 退场动画完成帧存在竞争，末帧残影会停一拍（收尾停顿）；
        // 2) Liquid Glass 的背景采样不完全跟随 SwiftUI opacity，窗口 alpha 保证玻璃同步淡出。
        fadeOutGeneration &+= 1
        let generation = fadeOutGeneration
        NSAnimationContext.runAnimationGroup({ [panel] context in
            context.duration = DS.Anim.closeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, generation == self.fadeOutGeneration, !self.isVisible else { return }
                self.panel.orderOut(nil)
                self.panel.alphaValue = 1
            }
        })
    }

    /// 打断进行中的淡出：用零时长动画组顶掉在飞的 alpha 动画（直接赋值会被后续动画帧覆盖）。
    private func cancelFadeOut() {
        NSAnimationContext.runAnimationGroup { [panel] context in
            context.duration = 0
            panel.animator().alphaValue = 1
        }
    }

    /// 立即收起（无退场延时）：用于自动粘贴前——面板本是 key window，
    /// 必须先 orderOut 把 key 焦点交回原 App，随后合成的 ⌘V 才会落到目标输入框。
    func hideImmediately() {
        guard isVisible else { return }
        removeMonitors()
        isVisible = false
        let previewOpen = model.previewItem != nil
        model.endPresentation()
        if previewOpen { panel.contentView?.layoutSubtreeIfNeeded() }
        panel.orderOut(nil)
        cancelFadeOut()
        // 把焦点还给唤出前的 App，随后合成的 ⌘V 才落回它的输入框。
        previousApp?.activate()
    }

    /// 清理后立即丢弃旧快照，避免旧卡片在下次唤出时短暂闪现。
    func historyCleared() {
        if isVisible { hideImmediately() }
        model.invalidateHistory()
    }

    /// 仅隐藏时后台更新首屏，避免打断浏览。
    func refreshSnapshotIfHidden() {
        guard !isVisible else { return }
        model.refreshWhileHidden()
    }

    func setChopOverlayBuilder(_ builder: @escaping ChopOverlayBuilder) {
        model.setOverlayBuilder(builder)
    }

    /// 全局 ⌥X（EntityHUD 展开，01 §4.1 B）：显示面板并直接挂上该条目的分词层。
    func presentChopOverlay(for item: ClipItem) {
        if !isVisible { show() }
        model.presentChopOverlay(for: item)
    }

    func setPasteHandler(_ handler: @escaping SummonPasteHandler) {
        model.setPasteHandler(handler)
    }

    /// App 终止时显式拆除监听器与异步任务（零泄露清单）。
    func tearDown() {
        removeMonitors()
        // 波浪 signpost 区间收尾：退出时面板若可见且指针在条内，gain>0 的区间要闭合。
        model.wave.pointerExited()
        model.tearDown()
        panel.orderOut(nil)
        isVisible = false
    }

    // MARK: - 定位

    private func updateLayout() {
        let anchor = placementAnchor
            ?? SelectionGrabber.caretRect()
            ?? CGRect(origin: NSEvent.mouseLocation, size: .zero)
        let screen = NSScreen.screens.first { $0.frame.contains(anchor.origin) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? .zero
        let panelSize = SummonPanelLayout.panelSize(
            itemCount: model.items.count,
            selectedIndex: model.selectedIndex,
            availableWidth: visibleFrame.width,
            overlayPresented: model.hasOverlay,
            searching: model.isSearching || model.showsFilters
        )
        let frame = PanelPlacement.frame(
            panelSize: panelSize,
            anchor: anchor,
            gap: DS.Metrics.caretGap,
            visibleFrame: visibleFrame
        )
        panel.setFrame(frame, display: false)
    }

    // MARK: - 监听器（成对安装/移除，零泄露清单）

    private func installMonitors() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDown(event)
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.hide()
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        let command = Self.command(for: event)

        // 输入法组合期间必须把全部按键交给 NSTextInputClient（候选词/取消组合等）。
        // 非组合期间仍优先执行面板导航键；普通文本交给隐藏搜索框。
        if model.imeInputActive {
            if isComposingText { return event }
            if let command {
                let consumed = model.handle(command)
                if command == .escape, !consumed { hide(); return nil }
                return consumed ? nil : event
            }
            return event
        }

        if let command {
            let consumed = model.handle(command)
            if command == .escape, !consumed { hide(); return nil }
            return consumed ? nil : event
        }

        if model.hasOverlay { return event }
        return handleSearchKey(event)
    }

    /// 非 IME 态的搜索输入：`⌫` 删字符、`/` 升级接管输入法、可打印 ASCII 并入查询（01 §3.6）。
    private func handleSearchKey(_ event: NSEvent) -> NSEvent? {
        if event.keyCode == 51 {                     // delete / backspace
            return model.deleteSearchCharacter() ? nil : event
        }
        if event.charactersIgnoringModifiers == "/" {
            model.beginIMEInput()
            return nil
        }
        guard let characters = event.characters, characters.count == 1,
              let character = characters.first, character.isASCII,
              character.isLetter || character.isNumber || character.isPunctuation
                || character.isSymbol || character == " " else {
            return event
        }
        model.appendSearchCharacter(character)
        return nil
    }

    /// 输入法组合需要应用处于激活态，并由承载 TextField 的 panel 保持 key。
    /// `/` 与点击搜索胶囊统一走这里，避免鼠标入口只改状态却没有可输入窗口。
    private func activateIMEInput() {
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    private var isComposingText: Bool {
        (panel.firstResponder as? NSTextInputClient)?.hasMarkedText() ?? false
    }

    private func removeMonitors() {
        if let localKeyMonitor { NSEvent.removeMonitor(localKeyMonitor) }
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor) }
        localKeyMonitor = nil
        globalClickMonitor = nil
    }

    private static func command(for event: NSEvent) -> SummonPanelCommand? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        return SummonKeyMap.command(
            keyCode: event.keyCode,
            option: flags.contains(.option),
            command: flags.contains(.command),
            digitModifier: Settings.digitModifier
        )
    }

    // MARK: - 失焦即关

    func windowDidResignKey(_ notification: Notification) {
        hide()
    }

}
