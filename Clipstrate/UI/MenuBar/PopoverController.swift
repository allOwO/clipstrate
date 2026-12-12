import AppKit
import SwiftUI

/// 菜单栏 Popover 的唯一持有者（02 §6：锚定 statusItem 按钮下方的玻璃 NSPanel，
/// 非 NSPopover、无箭头；失焦即关）。预热常驻隐藏，点击图标 toggle。
@MainActor
final class PopoverController: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    let model: PopoverModel                          // internal：测试观察加载状态
    private var globalClickMonitor: Any?
    private var keyMonitor: Any?
    private var reloadTask: Task<Void, Never>?
    private(set) var isVisible = false

    var onSettings: () -> Void = {}
    var onAbout: () -> Void = {}

    init(historyStore: HistoryStore?, blobStore: BlobStore?) {
        model = PopoverModel(historyStore: historyStore, blobs: blobStore)
        panel = HistoryPanel(
            contentRect: NSRect(x: 0, y: 0, width: PopoverView.width, height: PopoverView.height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()

        panel.level = .popUpMenu
        panel.isMovable = false
        panel.isReleasedWhenClosed = false           // 复用不重建（零泄露清单）
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.delegate = self
    }

    /// 菜单栏面板第一次使用时再创建内容，启动时不重复加载另一份历史。
    private func mountIfNeeded() {
        guard !(panel.contentView is NSHostingView<PopoverView>) else { return }
        let root = PopoverView(
            model: model,
            blobStore: model.blobs,
            onSettings: { [weak self] in self?.hide(); self?.onSettings() },
            onAbout: { [weak self] in self?.hide(); self?.onAbout() }
        )
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        panel.contentView = host
    }

    func setCopyHandler(_ handler: @escaping (ClipItem) -> Void) {
        model.onCopy = { [weak self] item in
            handler(item)
            self?.hide()
        }
    }

    /// 点击菜单栏图标：显示则关，隐藏则锚定按钮下方弹出。
    func toggle(relativeTo button: NSStatusBarButton) {
        isVisible ? hide() : show(relativeTo: button)
    }

    func show(relativeTo button: NSStatusBarButton) {
        guard !isVisible, let buttonWindow = button.window else { return }

        // 按钮在屏幕坐标下的 frame，据此把 Popover 顶边对齐按钮下方、右缘对齐。
        let buttonRect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        var origin = CGPoint(
            x: buttonRect.maxX - PopoverView.width,
            y: buttonRect.minY - PopoverView.height - 6
        )
        if let screen = buttonWindow.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - PopoverView.width - 8)
            origin.y = max(origin.y, visible.minY + 8)
        }
        panel.setFrameOrigin(origin)
        mountIfNeeded()
        reloadTask = Task { [weak model] in
            guard !Task.isCancelled else { return }
            await model?.reload()
        }
        panel.orderFrontRegardless()
        panel.makeKey()                              // 允许搜索框接收键盘输入
        installMonitors()
        isVisible = true
    }

    func hide() {
        guard isVisible else { return }
        removeMonitors()
        isVisible = false
        let previewOpen = model.previewItem != nil
        model.trimToFirstPage()
        if previewOpen { panel.contentView?.layoutSubtreeIfNeeded() }
        panel.orderOut(nil)
    }

    /// App 终止时显式拆除（零泄露清单）。
    func tearDown() {
        removeMonitors()
        model.tearDown()
        panel.orderOut(nil)
        isVisible = false
    }

    private func installMonitors() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === panel,
                  (panel.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return event }
            if event.keyCode == 53 {
                if !model.cancelTransientUI() { hide() }
                return nil
            }
            if model.previewItem != nil, event.keyCode == 123 || event.keyCode == 124 {
                model.movePreview(by: event.keyCode == 123 ? -1 : 1)
                return nil
            }
            if event.keyCode == 16, event.modifierFlags.contains(.command) {
                model.togglePreview()
                return nil
            }
            return event
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.hide()
        }
    }

    private func removeMonitors() {
        reloadTask?.cancel()
        reloadTask = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor) }
        globalClickMonitor = nil
    }

    // MARK: - 失焦即关

    func windowDidResignKey(_ notification: Notification) {
        hide()
    }
}

private final class HistoryPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}
