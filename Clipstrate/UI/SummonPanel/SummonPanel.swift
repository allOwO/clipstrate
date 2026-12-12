import AppKit

/// 唤出面板窗口（02 §6）：无边框、非激活；可成为 key 以接收键盘，但不抢 App 激活态。
/// 双指拖动冻结的工作区不在此处：ScrollEventRescue 以 App 级 monitor 覆盖所有窗口。
final class SummonPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    // 窗口复用，上一轮轻扫的惯性可能在重新唤出后才投递。等本轮有真实手势
    // 再接收惯性，不靠固定延迟，以免吞掉用户马上开始的下一次滑动。
    private var awaitingGesture = false

    func orderFrontForPresentation() {
        awaitingGesture = true
        orderFrontRegardless()
    }

    func isPreviousMomentum(_ event: NSEvent) -> Bool {
        guard awaitingGesture else { return false }
        if !event.momentumPhase.isEmpty { return true }
        if event.phase.contains(.began) || event.phase.contains(.changed) {
            awaitingGesture = false
        }
        return false
    }
}
