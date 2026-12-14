import AppKit
import SwiftUI

/// 唤出面板内容（01 §3.2 变体 C）：无外层容器、独立玻璃卡片、底边对齐。
/// 卡片视觉、两层焦点与三类内容渲染集中在此；搜索态由 T1.9 继续扩展。
struct SummonPanelView: View {
    @ObservedObject var model: SummonPanelModel

    private enum ScrollTarget { case strip }

    // 进场是整次唤出的状态。懒加载、搜索或异步刷新换入的卡直接采用当前状态，
    // 不再由每张卡的 onAppear 重新起一条延时动画。第 0 代预热时正常绘制。
    @State private var enteredEpoch = 0
    private var cardsVisible: Bool {
        model.presentationEpoch == 0 || (model.isPanelPresented && enteredEpoch == model.presentationEpoch)
    }

    /// PanelController 已按屏幕和内容状态显式设置窗口大小。无需在卡片动画的
    /// 每一帧再向 SwiftUI 询问最小、理想和最大内容尺寸。
    func makeHostingView() -> NSHostingView<Self> {
        let host = NSHostingView(rootView: self)
        host.sizingOptions = []
        return host
    }

    var body: some View {
        ZStack {
            searchInput

            cardLayer
                .opacity(!model.hasOverlay ? 1 : DS.Metrics.overlayDimOpacity)
                .allowsHitTesting(!model.hasOverlay)
                .animation(.easeInOut(duration: DS.Anim.ringFadeDuration), value: model.hasOverlay)

            if let item = model.previewItem {
                HistoryPreview(
                    item: item, query: model.resultQuery, store: model.historyStore, blobs: model.blobStore,
                    actionTitle: Settings.returnAction == .paste ? "粘贴" : "复制",
                    activate: { model.handle(.activate) },
                    move: model.items.count > 1 ? { model.handle($0 < 0 ? .moveLeft : .moveRight) } : nil,
                    close: { model.closePreview() }
                )
                .id(item.contentHash)
                .frame(maxWidth: DS.Metrics.chopOverlayMaxWidth, maxHeight: 410)
                .glassSurface(cornerRadius: 22)
            } else if let overlayView = model.overlayView {
                overlayView
                    .frame(maxWidth: DS.Metrics.chopOverlayMaxWidth)
                    .transition(MotionPolicy.overlayTransition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 常驻但不可见的唯一文本输入客户端。面板唤出后立即聚焦，因此输入法可直接开始组合；
    /// 查询为空时搜索胶囊仍保持隐藏，不改变无框卡片条的视觉。
    private var searchInput: some View {
        SummonSearchInput(
            text: Binding(
                get: { model.searchQuery },
                set: { model.setSearchQuery($0) }
            ),
            isActive: model.imeInputActive
        )
        .frame(width: 1, height: 1)
        .opacity(0.001)
    }

    private var cardLayer: some View {
        let growth: Animation? = MotionPolicy.prefersReducedMotion ? nil :
            (model.isScrolling ? DS.Anim.cardGrowScrolling : DS.Anim.cardGrow)
        return VStack(spacing: DS.Metrics.hintPillGap) {
            if model.isSearching || model.showsFilters { searchCapsule }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    if model.items.isEmpty {
                        emptyState
                    } else {
                        // 卡片各自的玻璃归到一个容器里渲染（spacing 0：不让相邻卡的玻璃形状
                        // 互相融合，保持「独立玻璃卡片」的观感），避免每张卡各起一遍背景采样。
                        GlassEffectContainer(spacing: 0) {
                            LazyHStack(alignment: .bottom, spacing: DS.Metrics.cardSpacing) {
                                ForEach(model.items.enumerated(), id: \.element.contentHash) { index, item in
                                    let distance = abs(index - model.selectedIndex)
                                    SummonCardView(
                                        item: item,
                                        index: index,
                                        isSelected: index == model.selectedIndex,
                                        focusedActionIndex: index == model.selectedIndex ? model.focus.actionIndex : nil,
                                        model: model,
                                        query: model.resultQuery,
                                        timeEpoch: index == model.selectedIndex ? model.presentationEpoch : 0
                                    )
                                    .equatable()
                                    // 波浪放大（「完整特效」）：纯 visualEffect 变换，不参与
                                    // 布局与命中，选中卡不参与；挂在槽位 frame 之内、卡片
                                    // 视觉组合之外，缩放的是整张玻璃卡。指针在条内按光标算,
                                    // 不在时凸形按与选中卡的档位距离跟着键盘走。
                                    .waveMagnify(
                                        model.wave,
                                        distanceFromSelection: distance
                                    )
                                    .modifier(CardEntrance(
                                        index: index, visible: cardsVisible, closing: !model.isPanelPresented
                                    ))
                                    // 固定高度底对齐槽位：卡片长大只在槽内向上发生，
                                    // 不改变行高、不引起纵向重排或向下过冲。
                                    .frame(height: DS.Metrics.cardSelected.height, alignment: .bottom)
                                    // 动画必须包住槽位，否则 SwiftUI 先把顶边跳到终点，
                                    // 再从上向下长高，造成整张卡的底边跳动。
                                    // 邻卡波浪与选中卡共用同一曲线，影响半径外不启动事务。
                                    .animation(growth, value: min(distance, WaveMagnify.settledSteps))
                                }
                            }
                        }
                        // 显式给出卡片条的精确总宽（cardStripWidth 与本条布局同一套公式）。
                        // LazyHStack 只实体化视口内的卡，未实体化的宽度由 SwiftUI 估算；而本条
                        // 卡片宽度不一致（选中 252 / 其余 128），估算值随滚动位置漂移，
                        // ScrollView 的可滚动范围便忽长忽短——表现为「滑到一半突然滑不动」。
                        // 高度同样定死：每张卡都在 cardSelected.height 的固定槽位里，
                        // 两轴都不留给 SwiftUI 估算，contentSize 才稳定。
                        .frame(
                            width: stripWidth,
                            height: DS.Metrics.cardSelected.height,
                            alignment: .bottomLeading
                        )
                        // 让边缘卡片与横向裁剪线保持距离，纵向另做渐隐。
                        .padding(SummonPanelLayout.shadowPadding)
                        // 命中兜底：面板是无边框透明窗口，卡间缝隙 / 未选中卡上方留白
                        // 原本 hitTest 为 nil（点击穿透区）——光标落在缝里滚动手势会被
                        // 窗口整段丢弃（「指针放缝里就划不动」）。近乎不可见的背景把整条
                        // 滚动区变成可命中，也顺带避免缝隙点击误穿透到面板下方的 App。
                        .background(Color.black.opacity(0.001))
                        .id(ScrollTarget.strip)
                    }
                }
                .scrollIndicators(.hidden)
                // 横向限制在视口内，纵向放开系统硬裁剪，再让玻璃的长投影在提示胶囊前淡出。
                // 整个视口共用一个静态遮罩，不给每张卡增加模糊层。
                .scrollClipDisabled()
                .mask { CardShadowFade() }
                .clipShape(HorizontalOnlyClip(verticalBleed: SummonPanelLayout.shadowBleed))
                // 裁剪形状纵向外扩，命中区域别跟着扩：交互范围钉回视口矩形，
                // 免得卡片条上下的空白（提示胶囊那一带）把点击吞掉。
                .contentShape(Rectangle())
                // 波浪坐标系挂在 ScrollView 容器（不随内容滚动）：指针与卡片 frame 同源，
                // 滚动中指针不动、卡片 frame 逐帧变化，波浪自动跟随流过的卡。
                .coordinateSpace(name: WaveMagnify.coordinateSpaceName)
                .onContinuousHover(coordinateSpace: .named(WaveMagnify.coordinateSpaceName)) { phase in
                    switch phase {
                    case .active(let location):
                        model.wave.pointerMoved(to: location.x)
                    case .ended:
                        model.wave.pointerExited()
                    }
                }
                // 滚动相位喂给 model：滚动中悬停实时选中（扫卡跟手），非滚动时位移判据挡被动悬停。
                .onScrollPhaseChange { _, newPhase in
                    model.scrollPhaseChanged(isScrolling: newPhase != .idle)
                }
                // 唤出时选中与波浪要先回到首卡，不让上轮的选择动画混入本轮进场。
                .transaction { [resetting = model.isPanelPresented && !cardsVisible] transaction in
                    if resetting { transaction.disablesAnimations = true }
                }
                .onChange(of: model.presentationEpoch, initial: true) { _, epoch in
                    guard model.isPanelPresented else { return }
                    // 直接对齐整条内容的起点，包含左侧留白。首卡可能尚未实例化，
                    // 或在隐藏期间被刚复制的条目替换，不依赖它的身份。
                    if epoch > 1, !model.items.isEmpty {
                        proxy.scrollTo(ScrollTarget.strip, anchor: .leading)
                    }
                    enteredEpoch = epoch
                }
                .onChange(of: model.resultRevision) { _, _ in
                    if !model.items.isEmpty { proxy.scrollTo(ScrollTarget.strip, anchor: .leading) }
                }
                .onChange(of: model.selectedIndex) { _, index in
                    // 悬停触发的选中只放大不滚动；键盘导航才滚动定位（瞬时，无滚动动画）。
                    guard model.shouldAutoScrollToSelection(),
                          model.items.indices.contains(index) else { return }
                    proxy.scrollTo(model.items[index].contentHash, anchor: .center)
                }
            }
            .frame(height: DS.Metrics.cardSelected.height + SummonPanelLayout.shadowPadding * 2)

            SummonHintPill(model: model, canPreview: !model.items.isEmpty)
        }
        .padding(.vertical, SummonPanelLayout.verticalPadding)
    }

    /// 卡片条的精确总宽，与 LazyHStack 的实际排布同一套公式（见 cardStripWidth）。
    private var stripWidth: CGFloat {
        SummonPanelLayout.cardStripWidth(
            itemCount: model.items.count,
            selectedIndex: model.selectedIndex
        )
    }

    private var emptyState: some View {
        Text(model.isSearching ? "无匹配" : "尚无剪贴板历史")
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
            .glassSurface(cornerRadius: 999)
            .frame(maxWidth: .infinity, minHeight: DS.Metrics.cardSelected.height)
    }

    /// 搜索胶囊（01 §3.6）：🔍 + 查询词 + 匹配数。输入由常驻隐藏 TextField 接收，
    /// 胶囊仅负责显示，因此中英文都能从第一个字符直接搜索。
    private var searchCapsule: some View {
        HStack(spacing: 6) {
            if model.showsFilters {
                HistoryFilterBar(
                    filter: Binding(get: { model.filter }, set: { model.setFilter($0) }),
                    store: model.historyStore, close: { model.toggleFilters() }
                )
            }
            if !model.searchQuery.isEmpty {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Text(model.searchQuery)
                    .font(.system(size: 13))
                    .lineLimit(1).truncationMode(.head)
                    .frame(maxWidth: model.showsFilters ? 180 : 400, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.isSearching {
                Text(model.items.isEmpty ? "无匹配" : "\(model.matchCount)")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .glassSurface(cornerRadius: 999)
        .contentShape(Capsule())
        .onTapGesture { model.beginIMEInput() }
    }
}

/// 遮罩上下扩展到与 HorizontalOnlyClip 一样大。渐变从卡底描边之外开始，
/// 保留近处接触阴影，逐渐收掉在相邻卡片下方连成灰带的远端投影。
struct CardShadowFade: View {
    private static let start: CGFloat = 4
    private static let end = SummonPanelLayout.shadowPadding + DS.Metrics.hintPillGap - 2

    var body: some View {
        let bleed = SummonPanelLayout.shadowBleed
        let inset = bleed + SummonPanelLayout.shadowPadding
        let height = DS.Metrics.cardSelected.height + 2 * inset
        LinearGradient(
            colors: [.black, .black.opacity(0.35), .clear],
            startPoint: UnitPoint(x: 0.5, y: 1 - (inset - Self.start) / height),
            endPoint: UnitPoint(x: 0.5, y: 1 - (inset - Self.end) / height)
        )
        .padding(.vertical, -bleed)
    }
}

/// 只裁水平方向的裁剪形状：纵向按 `verticalBleed` 外扩，把卡片玻璃阴影放出视口。
/// 配 `.scrollClipDisabled()` 用——单靠 scrollClipDisabled 会连横向一起放开，
/// 滚出视口的卡片就画到窗口边上去了。
struct HorizontalOnlyClip: Shape {
    let verticalBleed: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(rect.insetBy(dx: 0, dy: -verticalBleed))
    }
}

/// SwiftUI 的透明 TextField 不保证会成为 first responder；显式使用 AppKit 文本输入客户端，
/// 才能让拼音等输入法在第一个按键时收到 marked-text 组合事件。
private struct SummonSearchInput: NSViewRepresentable {
    @Binding var text: String
    let isActive: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> SummonSearchTextField {
        let field = SummonSearchTextField()
        field.delegate = context.coordinator
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.stringValue = text
        return field
    }

    func updateNSView(_ field: SummonSearchTextField, context: Context) {
        context.coordinator.text = $text

        let isComposing = (field.currentEditor() as? NSTextInputClient)?.hasMarkedText() ?? false
        if field.stringValue != text, !isComposing {
            field.stringValue = text
            if let editor = field.currentEditor() {
                editor.string = text
                editor.selectedRange = NSRange(location: (text as NSString).length, length: 0)
            }
        }
        field.inputActive = isActive
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            text.wrappedValue = field.stringValue
        }
    }
}

@MainActor
private final class SummonSearchTextField: NSTextField {
    var inputActive = false {
        didSet { updateFirstResponder() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateFirstResponder()
    }

    private func updateFirstResponder() {
        guard let window else { return }
        if inputActive {
            if currentEditor() == nil {
                window.makeFirstResponder(self)
            }
        } else if let editor = currentEditor(), window.firstResponder === editor {
            window.makeFirstResponder(nil)
        }
    }
}

private struct SummonCardView: View, Equatable {
    let item: ClipItem
    let index: Int
    let isSelected: Bool
    let focusedActionIndex: Int?
    // 只用来分发操作和访问固定的 blobStore。可变显示状态由外层观察并按值传入。
    let model: SummonPanelModel
    let query: String
    let timeEpoch: Int

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.index == rhs.index && lhs.isSelected == rhs.isSelected
            && lhs.focusedActionIndex == rhs.focusedActionIndex
            && lhs.query == rhs.query && lhs.timeEpoch == rhs.timeEpoch
            && lhs.item == rhs.item
    }

    private var size: CGSize {
        isSelected ? DS.Metrics.cardSelected : DS.Metrics.cardUnselected
    }

    /// 选中描边的透明度：未选中为 0（视图仍在，见 overlay 处注释）；
    /// 动作层聚焦时淡下去，把强调让给动作胶囊自己的描边。
    private var ringOpacity: Double {
        guard isSelected else { return 0 }
        return focusedActionIndex == nil ? 1 : DS.Metrics.actionLayerRingOpacity
    }

    var body: some View {
        // 构造一次 ClipCardPresentation 就要 trim 字符串（图片卡还要过 ByteCountFormatter），
        // 而 header / content / 无障碍标签都要用它——按计算属性写会在一次 body 求值里重复构造。
        let presentation = ClipCardPresentation(item: item)
        return VStack(alignment: .leading, spacing: 0) {
            Button(action: { model.activateCard(at: index) }) {
                VStack(alignment: .leading, spacing: 0) {
                    header(presentation)
                    content(presentation)
                }
                .padding([.horizontal, .top], 10)
                .padding(.bottom, isSelected && item.kind == .text ? 0 : 10)
                .contentShape(RoundedRectangle(cornerRadius: DS.Metrics.cardCornerRadius, style: .continuous))
            }
            .buttonStyle(.plain)
            if isSelected, item.kind == .text {
                actions.padding([.horizontal, .bottom], 10)
            }
        }
        // 文本只按目标尺寸排版一次。图片跟随外框的实际尺寸向右上长大。
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .transaction(value: isSelected) { transaction in
            if item.kind != .image { transaction.animation = nil }
        }
        .frame(width: size.width, height: size.height, alignment: .bottomLeading)
        .contentShape(RoundedRectangle(cornerRadius: DS.Metrics.cardCornerRadius, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("第 \(index + 1) 条，\(presentation.typeLabel)，\(presentation.body)")
        .overlay(alignment: .topTrailing) {
            if isSelected {
                PreviewButton { model.handle(.togglePreview) }
                    .transition(.identity)
            }
        }
        // 内容一律裁到卡片轮廓内（在 glass/描边/阴影之前），任何内容都不外溢。
        .clipShape(RoundedRectangle(cornerRadius: DS.Metrics.cardCornerRadius, style: .continuous))
        // 不给选中卡加灰 tint：选中已由「放大 + 强调色描边」表达；
        // 若再改背景明暗，切换时会明暗跳变、显得刺眼（闪）。
        // 已有选中生长与指针波浪，不再让每块玻璃独立追踪同一指针。
        .glassSurface(cornerRadius: DS.Metrics.cardCornerRadius)
        // 描边**恒定存在**、只动透明度——绝不要写成 `if isSelected { 描边 }`。
        // 条件内容会走插入/移除过渡，而移除的语义是「把视图从布局里摘出去、按它最后一次
        // 的几何继续画」：卡片这边 252×196 缩回 128×126、卡片条重排左移，那圈描边却留在
        // 旧的选中态尺寸和旧位置上淡出 0.12s，于是比卡片大一圈、位置对不上，多出的 124pt
        // 还探到下一张卡底下被压住。滚动中换卡 29ms 一次而淡出要 120ms，任一时刻有约 4 圈
        // 这样的孤立描边在飞（2026-07-30 实测截图）。恒定存在则永远在布局里，严格跟着
        // frame 动画走，只有 alpha 在变。
        .overlay {
            RoundedRectangle(cornerRadius: DS.Metrics.cardCornerRadius, style: .continuous)
                .stroke(DS.Colors.selectionRing, lineWidth: DS.Metrics.selectionRingWidth)
                .opacity(ringOpacity)
        }
        // 不再叠显式 shadow：glassEffect 自带四周均匀的 Liquid Glass 投影。
        .onHover { hovering in if hovering { model.hoverSelect(at: index) } }
    }

    private func header(_ presentation: ClipCardPresentation) -> some View {
        HStack(spacing: 5) {
            // 序号左置、不裁切。1–9 用强调色（对应 ⌘1–9 快捷键，便于一眼定位）；其余淡显。
            Text("\(index + 1)")
                .font(DS.Typography.badge)
                .foregroundStyle(index < 9 ? DS.Colors.accent : Color.secondary)
                .frame(minWidth: 16, minHeight: 16)
                .padding(.horizontal, 2)
                .background(
                    (index < 9 ? DS.Colors.accent.opacity(0.16) : Color.primary.opacity(0.08)),
                    in: Capsule()
                )

            Text(presentation.typeLabel)
                .font(DS.Typography.cardTypeLabel)
                .tracking(0.4)
                .foregroundStyle(.tertiary)
                .fixedSize()

            Spacer(minLength: 2)

            if let sourceName = presentation.sourceName {
                SourceAppBadge(bundleID: item.appBundleID, name: sourceName, query: query)
            }
            if isSelected {
                Text(ClipTime.relative(item.lastUsedAt))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .frame(height: 16)
        .padding(.trailing, isSelected ? PreviewButton.width + 2 : 0)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private func content(_ presentation: ClipCardPresentation) -> some View {
        switch item.kind {
        case .text:
            TextCardContent(
                item: item,
                presentation: presentation,
                query: query,
                isSelected: isSelected,
                blobStore: model.blobStore
            )
        case .image:
            ImageCardContent(
                item: item,
                presentation: presentation,
                query: query,
                isSelected: isSelected,
                blobStore: model.blobStore
            )
        case .file:
            FileCardContent(item: item, presentation: presentation, query: query, isSelected: isSelected)
        }
    }

    private var actions: some View {
        HStack(spacing: 6) {
            ActionCapsule(title: "纯文本", isFocused: focusedActionIndex == 0, action: { model.activateAction(0) })
            ActionCapsule(title: "✂︎ 分词", isFocused: focusedActionIndex == 1, action: { model.activateAction(1) })
        }
        .padding(.top, 8)
    }
}

/// 动画只作用于外层变换，不随唤出重新创建卡片、图标和媒体加载任务。
private struct CardEntrance: ViewModifier {
    let index: Int
    let visible: Bool
    let closing: Bool

    func body(content: Content) -> some View {
        let resting = visible || MotionPolicy.prefersReducedMotion
        // 保留逐卡上浮，缓出到位即停，避免弹簧尾段与第一次扫卡同时更新玻璃轮廓。
        let enter = Animation.timingCurve(0.2, 0.75, 0.25, 1, duration: 0.20)
            .delay(Double(min(index, 6)) * DS.Anim.entranceStagger)
        let exit = Animation.easeIn(duration: DS.Anim.closeDuration)
        // 预热 → 首次唤出先无动画复位，再由 enteredEpoch 触发进场。
        let animation: Animation? = visible ? MotionPolicy.animation(enter)
            : (closing ? MotionPolicy.animation(exit) : nil)
        content
            .opacity(visible ? 1 : 0)
            .offset(y: resting ? 0 : DS.Anim.entranceRise)
            .scaleEffect(resting ? 1 : DS.Anim.entranceScale, anchor: .bottom)
            .animation(animation, value: visible)
    }
}

private struct TextCardContent: View {
    let item: ClipItem
    let presentation: ClipCardPresentation
    let query: String
    let isSelected: Bool
    let blobStore: BlobStore?

    @State private var richText: AttributedString?

    var body: some View {
        Group {
            if !query.isEmpty {
                SearchHighlight.text(item.searchExcerpt ?? presentation.body, query: query)
            } else if let richText {
                Text(richText)
            } else {
                Text(presentation.body)
            }
        }
        .font(isSelected ? DS.Typography.cardBody : DS.Typography.cardBodyCompact)
        .foregroundStyle(.primary)
        .lineSpacing(2)
        .lineLimit(isSelected ? 6 : 4)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: query.isEmpty ? item.blobPath : nil) {
            guard query.isEmpty, item.isRich, let blobStore else { return }
            richText = await CardAssetLoader.shared.richText(for: item, store: blobStore)
        }
    }
}

private struct ImageCardContent: View {
    let item: ClipItem
    let presentation: ClipCardPresentation
    let query: String
    let isSelected: Bool
    let blobStore: BlobStore?

    @State private var thumbnail: CGImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // Color.clear 定尺（受卡片约束），图片作 overlay：overlay 恒等于底视图尺寸，
            // 因此超宽图（如 1400×128）scaledToFill 只会在内部溢出、被 clipShape 裁掉，
            // 绝不会撑大布局顶出卡片。ZStack 会取最大子视图尺寸，故不能用。
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if let thumbnail {
                        Image(decorative: thumbnail, scale: 1)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(systemName: presentation.symbolName)
                            .font(.system(size: isSelected ? 38 : 30, weight: .light))
                            .foregroundStyle(.secondary)
                    }
                }
                .background(DS.Colors.placeholderFill)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            // 固定为一行，选中时新增的日期不能把缩略图底边往上顶。
            HStack(spacing: 4) {
                if isSelected || !query.isEmpty {
                    SearchHighlight.text(presentation.body, query: query)
                }
                if let meta = presentation.meta {
                    Text(meta).foregroundStyle(.secondary)
                }
            }
            .font(DS.Typography.cardMeta)
            .lineLimit(1)
            .frame(height: 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .task(id: item.thumbPath) {
            guard let name = item.thumbPath, let blobStore else { return }
            thumbnail = await CardAssetLoader.shared.thumbnail(named: name, store: blobStore)
        }
    }
}

private struct FileCardContent: View {
    let item: ClipItem
    let presentation: ClipCardPresentation
    let query: String
    let isSelected: Bool

    @State private var meta: String?
    @State private var icon: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(DS.Colors.placeholderFill)
                if let icon {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .padding(isSelected ? 18 : 12)
                } else {
                    Image(systemName: presentation.symbolName)
                        .font(.system(size: isSelected ? 38 : 30, weight: .light))
                        .foregroundStyle(.secondary)
                }
            }
            SearchHighlight.text(presentation.body, query: query)
                .font(DS.Typography.cardMeta)
                .lineLimit(1)
            if let meta {
                Text(meta)
                    .font(DS.Typography.cardMeta)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // 图标与元信息异步加载，不阻塞首次唤出的同步渲染（<100ms 预算）。
        .task(id: item.fileURLs) {
            let paths = item.fileURLs ?? []
            icon = await FileIconCache.shared.icon(path: paths.first)
            meta = await CardAssetLoader.shared.fileMeta(paths: paths)
        }
    }
}

@MainActor
private final class FileIconCache {
    static let shared = FileIconCache()
    private let cache = NSCache<NSString, NSImage>()

    private init() {
        cache.countLimit = 64
        cache.totalCostLimit = 8 * 1024 * 1024
    }

    /// async：命中缓存即返回；未命中才问 Launch Services。由卡片的 `.task` 在首次渲染后调用，
    /// 因此 `NSWorkspace.icon` 不落在唤出的同步渲染路径上。
    func icon(path: String?) async -> NSImage? {
        guard let path, !path.isEmpty else { return nil }
        if let cached = cache.object(forKey: path as NSString) { return cached }
        let icon = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(icon, forKey: path as NSString, cost: 128 * 128 * 4)
        return icon
    }
}

private struct SourceAppBadge: View {
    let bundleID: String?
    let name: String
    let query: String

    @State private var icon: NSImage?

    var body: some View {
        HStack(spacing: 3) {
            if let icon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 12, height: 12)
            }
            SearchHighlight.text(name, query: query)
                .font(.system(size: 11))
                .lineLimit(1)
        }
        .foregroundStyle(.secondary)
        .accessibilityLabel("来自 \(name)")
        // 来源角标出现在每张卡上：图标异步取，避免同步渲染时批量问 Launch Services。
        .task(id: bundleID) {
            icon = await SourceAppIconCache.shared.icon(bundleID: bundleID)
        }
    }
}

private struct ActionCapsule: View {
    let title: String
    let isFocused: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .background(isFocused ? DS.Colors.accent.opacity(0.16) : .clear, in: Capsule())
        .glassSurface(cornerRadius: 999, interactive: true)
        // 同卡片描边：恒定存在、只动透明度，不用条件内容（见 SummonCardView 的 overlay 注释）。
        // 胶囊尺寸不随聚焦变化，所以目前看不出错位，但机制一样，不留这个坑。
        .overlay {
            Capsule()
                .stroke(DS.Colors.selectionRing, lineWidth: 2)
                .opacity(isFocused ? 1 : 0)
        }
        .animation(.easeInOut(duration: DS.Anim.ringFadeDuration), value: isFocused)
    }
}

private extension SummonPanelFocus {
    var actionIndex: Int? {
        if case let .action(index) = self { return index }
        return nil
    }
}

private struct SummonHintPill: View {
    let model: SummonPanelModel
    let canPreview: Bool

    var body: some View {
        HStack(spacing: 11) {
            Button(action: { model.toggleFilters() }) {
                Label("筛选", systemImage: "line.3.horizontal.decrease.circle")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            Button(action: { model.handle(.togglePreview) }) {
                Label("预览", systemImage: "eye").contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .help("快速预览选中卡片 (⌘Y)")
            .disabled(!canPreview)
            hint("←→", "选择")
            if let digitKey = Self.digitHintKey { hint(digitKey, "快速粘贴") }
            hint("⏎", Settings.returnAction == .paste ? "/ 单击粘贴" : "/ 单击复制")
            hint("⌥⏎", "纯文本粘贴")
            hint("Tab", "分词")
            hint("打字", "搜索")
            hint("esc", "关闭")
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .fixedSize()
        .glassSurface(cornerRadius: 999)
    }

    /// 快速粘贴的按键提示，随「数字修饰键」设置变化（默认 ⌘1~9）。
    private static var digitHintKey: String? {
        switch Settings.digitModifier {
        case .none: "1~9"
        case .cmd: "⌘1~9"
        case .opt: "⌥1~9"
        }
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 3) {
            Text(key)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
            Text(label)
        }
    }
}

@MainActor
private final class SourceAppIconCache {
    static let shared = SourceAppIconCache()

    private let cache = NSCache<NSString, NSImage>()
    private var misses = Set<String>()

    private init() {
        cache.countLimit = 64
        cache.totalCostLimit = 8 * 1024 * 1024
    }

    func icon(bundleID: String?) async -> NSImage? {
        guard let bundleID, !bundleID.isEmpty, !misses.contains(bundleID) else { return nil }
        if let cached = cache.object(forKey: bundleID as NSString) { return cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            misses.insert(bundleID)
            return nil
        }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        cache.setObject(image, forKey: bundleID as NSString, cost: 32 * 32 * 4)
        return image
    }
}
