import AppKit
import OSLog
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Chip View

struct ChipView: View, Equatable {
    @ObservedObject private var iconRevision = AppIconRevision.shared
    /// Held, not observed: an observed runtime re-ran every card's body on every inventory change
    /// on every screen. What the body reads from it comes in as `optimisticState`; actions and
    /// menus read it live when they fire.
    let runtime: AppRuntime
    @EnvironmentObject var drawerStore: DrawerStore
    @EnvironmentObject var messagingStore: MessagingAppStore
    @EnvironmentObject var keptAppStore: KeptAppStore
    @EnvironmentObject var appMembershipController: AppMembershipController
    @Environment(\.colorScheme) private var colorScheme
    private var theme: DockThemeTokens { .resolved(for: colorScheme) }
    let item: StripItem
    /// 卡上要显示的那行字，由投影层算好（去掉应用名后缀 + 同一应用几张卡的公共段，issue #41）。
    /// **故意不给默认值**：漏传会静默显示成未处理的长标题，而这里所有测试都是纯几何、
    /// 没有一个检查 SwiftUI 调用点——缺的那个默认值就是回归测试本身（同 `scale` 那条铁律）。
    /// 完整标题走 `fullTitle`，只给 `.help()` 的系统 tooltip。
    let labelTitle: String
    /// 高度系数（`DockPanelHeight.scale`）。**故意不给默认值**：消息区曾因为它有默认值 1.0 而静默漏传，
    /// 在非中档下渲染成中档尺寸（见 AGENTS《Taskbar Size Tiers》）。漏传必须是编译错误。
    let scale: CGFloat
    let labelSizing: ChipLabelSizing
    /// 悬停效果档位。**同样故意不给默认值**——漏传是编译错误，理由见上面 `scale` 那条。
    /// `.quiet` 下悬停不产生任何视觉变化；长标题的全文浮层不受影响（它跟的是裸 `isHovering`）。
    let hoverStyle: HoverStyle
    /// 指针在不在这张卡上。**由任务条整条那块跟踪区算好后传进来**，卡片自己不再挂 `.onHover`
    /// （漏格 + 边界带方向，成因与实测见 `StripHoverResolution`）。同样故意不给默认值。
    let isHovered: Bool
    /// 右键菜单顶部要不要列 Dock 式窗口列表。只有「一个图标代表整个应用」的入口才 true
    ///（live 区 = `item.isAppLevelFallback`，消息区主窗卡 = 恒 true）；普通窗口卡自己就是
    /// 那个窗口，恒 false。**故意不给默认值**——漏传必须是编译错误（同 `scale` 那条铁律）。
    let showsWindowListInMenu: Bool
    /// This chip stands for the window that is in front right now (`StripProjection.frontWindowChipIDs`):
    /// the running dot stretches into a short bar. **No default on purpose** — an omission must be a
    /// compile error (same rule as `scale`): the two strip call sites both have the projection in hand.
    let isFrontWindow: Bool
    /// The optimistic overlay for `item.actionWindowID` (`AppRuntime.optimisticStatesByWindowID`).
    /// **No default on purpose** (same rule as `scale`): omitted, a just-clicked card would keep its
    /// old look until the inventory round-trip.
    let optimisticState: OptimisticWindowState?
    var iconOnly: Bool = false
    var showRunningDot: Bool = false
    /// 见 `EnvironmentValues.isDragCarrierSnapshot`：拍副本时不画圆点、不烘投影。
    @Environment(\.isDragCarrierSnapshot) private var isDragCarrierSnapshot
    @Environment(\.chipPillUsesGlass) private var pillUsesGlass
    @Environment(\.displayScale) private var displayScale
    /// A height drag is a new icon size every tick: reuse the rendered bitmap until it ends.
    @Environment(\.isTaskbarLayoutChanging) private var isTaskbarLayoutChanging
    /// 外部手势（重击/中键预览）触发的脉冲信号：nonce 变化即触发一次 fireTapPulse，
    /// 给活访达窗口预览那 ~200ms 反查延迟一个"点到了"的即时确认。默认 0 = 不脉冲。
    var pulseNonce: Int = 0
    /// 未读角标文本（消息应用的卡：消息区那枚图标，或常规区最左那张），`nil` = 不画。默认 `nil` 是**正确**的省略语义
    /// （绝大多数 chip 本来就没有角标），所以这一个可以有默认值——和 `scale` /
    /// `hoverStyle` 那种"漏传即静默渲染错"的性质不同。
    /// 画在 chip 内部而不是由调用方叠 ZStack，理由见 `ChipBadgeView`。
    var badgeText: String? = nil
    /// 这张卡的卡槽此刻是不是因为**正被拎在手里**而空着（`DragController.hiddenSlotPayload`）。
    /// 一变 true 就把按压缩放清掉：条内重排会挪动这张卡、SwiftUI 随即取消按压手势，
    /// `isTapPressed` 只能靠 1s 看门狗复位——落地显形那一刻它可能还是 0.93 或正在弹回，
    /// 和以 1.0 停稳的载体差一截（owner 2026-08-19「落位抖动」的成分之一）。卡藏着时清，
    /// 显形时必是 1.0。默认 `false` 是正确的省略语义（不拖动的卡不需要它），同 `badgeText`。
    var slotHidden: Bool = false
    /// 点击确认脉冲：与状态无关的按压回弹。激活「已可见」窗口在亮/暗轴上零变化,
    /// 没有它就"毫无反应"（owner 2026-07-06）。纯视图层信号,永不喂 planner/frontmost 轴（AGENTS）。
    /// 声明式 .animation(value:) 驱动（LauncherChip 僵尸动画教训:禁 repeatForever+复位）。
    @State private var isTapPressed = false

    /// Visual hover state: the real pointer hover OR forced (drag copy)，再受悬停档位一道总闸。
    /// 「安静」档下恒 false，于是图标不缩、应用名不冒、胶囊底色不提亮、整行不重排。
    private var showsHover: Bool { hoverStyle.showsExpressiveHover(isHovering: isHovered) }
    /// 安静档的悬停反馈（标准档恒 false，那一档的反馈是名字气泡）。
    private var quietHoverFeedback: Bool {
        hoverStyle.showsQuietHoverFeedback(isHovering: isHovered)
    }
    private var animationTraceKind: String {
        wouldShowTitle && !labelSizing.isIconOnly ? "window" : "icon"
    }

    /// 按压状态的诊断出口。状态机本身在 `ChipPressFeedback` 里，这里只补 trace。
    private func recordPressEvent(_ pressed: Bool) {
        ChipAnimationTrace.event(
            chipID: item.id,
            kind: animationTraceKind,
            event: ChipAnimationTraceEvent.tap(pressed),
            isTapPressed: pressed,
            showsHover: showsHover
        )
    }

    private func recordHoverEvent(_ hovering: Bool) {
        ChipAnimationTrace.event(
            chipID: item.id,
            kind: animationTraceKind,
            event: ChipAnimationTraceEvent.hover(hovering),
            isTapPressed: isTapPressed,
            showsHover: hoverStyle.isExpressive && hovering
        )
    }

    /// 乐观态优先（交互打磨 2026-06-13）：点击瞬间 chip 立刻按预测态渲染
    ///（minimize → 变暗），不等快照 round-trip，也不再转圈。
    private var effectiveStatus: String {
        optimisticState?.status.rawValue ?? item.status
    }

    private var effectiveIsOnDesktop: Bool {
        guard let optimistic = optimisticState else {
            return item.isOnDesktop
        }
        return optimistic.status == .active
    }

    /// A card that carries a title in the automatic / fixed-width modes (icon-only mode draws it as an
    /// icon card with an initial badge instead). The messaging zone's main chip is `iconOnly` and never does.
    private var wouldShowTitle: Bool { !iconOnly && (item.showsTitle || isMessagingAppWindow) }

    /// The initial for the corner disc: from the same trimmed string the title card would render.
    private var initialBadgeText: String? {
        guard WindowLabelPresentation.rendersInitialBadge(
            isIconOnly: labelSizing.isIconOnly, wouldShowTitle: wouldShowTitle) else { return nil }
        return WindowInitialText.resolve(title: labelTitle)
    }

    private var isMessagingAppWindow: Bool {
        guard let bid = item.bundleIdentifier else { return false }
        return !item.isAppLevelFallback && messagingStore.contains(bid)
    }

    var body: some View {
        Group {
            if wouldShowTitle && !labelSizing.isIconOnly {
                multiWindowChip
            } else {
                bareIconChip
            }
        }
        .animation(.easeInOut(duration: 0.2), value: item.showsTitle)
        // 卡槽一空就清按压（理由见 `slotHidden`）。卡此刻透明，这次回弹没人看得见。
        .onChange(of: slotHidden) { hidden in
            if hidden, isTapPressed { isTapPressed = false }
        }
    }

    /// Call sites wrap the card in `.equatable()`, so this decides whether the body runs again.
    /// **Every stored input the body or its menu reads must be compared here** — one left out
    /// renders stale until something else changes. `StripItem.rendersSame` skips only `bounds`.
    static func == (lhs: ChipView, rhs: ChipView) -> Bool {
        lhs.runtime === rhs.runtime
            && lhs.item.rendersSame(as: rhs.item)
            && lhs.labelTitle == rhs.labelTitle
            && lhs.scale == rhs.scale
            && lhs.labelSizing == rhs.labelSizing
            && lhs.hoverStyle == rhs.hoverStyle
            && lhs.isHovered == rhs.isHovered
            && lhs.showsWindowListInMenu == rhs.showsWindowListInMenu
            && lhs.isFrontWindow == rhs.isFrontWindow
            && lhs.optimisticState == rhs.optimisticState
            && lhs.iconOnly == rhs.iconOnly
            && lhs.showRunningDot == rhs.showRunningDot
            && lhs.pulseNonce == rhs.pulseNonce
            && lhs.badgeText == rhs.badgeText
            && lhs.slotHidden == rhs.slotHidden
    }

    // MARK: - Icon-only chip

    private var bareIconChip: some View {
        let capturedFullTitle = fullTitle
        // **纯图标卡的悬停不改变任何像素**，所以这里不挂动画驱动器。
        //
        // 应用名挪进图标上方的气泡之后，图标不再缩、槽位不再变，图标也从不按状态淡化
        // （owner 2026-08-02）——`ChipHoverProgress` 剩下的唯一作用是让一个可动画标量
        // 跑满 0.18s，每次悬停进出白白重算十来帧。横扫一排图标时这笔开销叠在主线程上，
        // 而主线程一忙 macOS 就**合并鼠标移动事件**，中间掠过的格子根本收不到悬停回调
        // ——正是 owner 说的「匀速划过很多来不及显示」。同一个机制在菜单上咬过一次，
        // 见 AGENTS《Menus, Panels, And Screens》那条 100ms 粘滞。
        //
        // 带标题的卡仍然要它：药丸底与描边的提亮是真的在动。
        let hover = ChipHoverVisual.resolve(progress: 0, scale: scale)
        let _ = ChipAnimationTrace.record(
            chipID: item.id,
            kind: "icon",
            visual: hover,
            isTapPressed: isTapPressed,
            showsHover: showsHover
        )
        return VStack(spacing: 0) {
            Spacer(minLength: 0)
            appIcon(size: hover.bareIconSize)
            // 槽位高度必须等于**静息**图标尺寸：这个 ZStack 是 .top 对齐的，
            // 槽位小于图标就会整块往下溢出（写死 36 而图标改成 40 时实测下移 4pt）。
            .frame(width: ChipPillMetrics.cardWidth * scale,
                   height: ChipPillMetrics.bareIconSlot * scale,
                   alignment: .top)
            // Anchored to the icon slot, not the 54pt card (the offset is measured from the slot's bottom
            // edge), then raised 5pt clear of the running indicator. Always opaque: it only tells windows
            // apart; minimized / off-desktop state is not its job.
            .overlay(alignment: .bottomTrailing) {
                if let initial = initialBadgeText {
                    WindowInitialBadge(text: initial, scale: scale)
                        .offset(y: ((ChipPillMetrics.chipHeight - ChipPillMetrics.bareIconSlot) / 2
                                    - WindowInitialBadge.bottomInset) * scale)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(width: ChipPillMetrics.cardWidth * scale,
               height: ChipPillMetrics.chipHeight * scale)
        // 拖起来的副本不画圆点（原生 Dock 同款：拖动时圆点消失，落位才回来）。
        // 位图在圆点那块因此是**透明**的，交接那一轮条上卡的圆点直接透出来——不会闪也不会晚。
        .overlay(alignment: .bottom) {
            if showRunningDot && !isDragCarrierSnapshot {
                Capsule()
                    .fill(theme.runningDot.color)
                    .frame(width: (isFrontWindow ? ChipPillMetrics.frontWindowBarWidth : ChipPillMetrics.runningDotSize) * scale,
                           height: (isFrontWindow ? ChipPillMetrics.frontWindowBarHeight : ChipPillMetrics.runningDotSize) * scale)
                    .padding(.bottom, ChipPillMetrics.runningDotBottomPadding * scale)
                    .animation(.easeInOut(duration: ChipPillMetrics.frontWindowBarAnimation), value: isFrontWindow)
            }
        }
        // 未读角标：**必须挂在两个缩放之前**，否则图标放大 / 按下回缩时它一动不动
        // （owner 2026-08-17 报「图标变大后数字红点是不是也要有变化」）。
        .overlay(alignment: .topTrailing) {
            if let badgeText {
                ChipBadgeView(text: badgeText, scale: scale)
            }
        }
        // 安静档的悬停反馈：整块轻微放大。放在运行点 overlay **之后**，图标和点一起放大；
        // 放在 `chipPressScale` 之前，按下去时两个缩放叠乘，像同一块东西被按住。
        // 卡宽 40 → 封顶规则算出 1.15、被上限截回 1.10，图标卡的观感一个像素不变。
        .chipQuietHoverScale(quietHoverFeedback,
                             cardWidth: ChipPillMetrics.cardWidth * scale,
                             scale: scale)
        .chipPressScale(isTapPressed)
        // 悬停既不由这张卡自己测、气泡也不由它自己发——两件事都归任务条那块整条跟踪区
        // （`StripHoverResolution`）。卡片这里只剩"照着 `isHovered` 画"。
        .contentShape(Rectangle())
        .onChange(of: isHovered) { recordHoverEvent($0) }
        .onTapGesture {
            runtime.toggle(windowID: item.actionWindowID)
        }
        // 按压跟着**按下**走，不再等 onTapGesture（那是鼠标抬起才触发的）。挂在 contentShape
        // 之后，命中区域与点击完全一致。
        .chipPressGesture(
            isPressed: $isTapPressed,
            pulseNonce: pulseNonce,
            onEvent: recordPressEvent
        )
        .nativeContextMenu { buildChipMenu() }
        .help(capturedFullTitle)
    }

    // MARK: - Labeled chip

    /// 药丸的底 + 描边，是这张卡上**唯一**还随悬停变化的东西。
    /// 逐帧插值的范围就到这里为止，理由见 `multiWindowChip` 里的注释。
    private var pillEmphasisBackground: some View {
        ChipHoverProgress(progress: showsHover ? 1 : 0) { progress in
            let shape = RoundedRectangle(cornerRadius: 10 * scale, style: .continuous)
            // 悬停进度的诊断采样点必须留在这里——它要的就是逐帧的 progress
            //（`DOCK_CHIP_ANIM_TRACE=1`，默认关）。
            let _ = ChipAnimationTrace.record(
                chipID: item.id,
                kind: "window",
                visual: ChipHoverVisual.resolve(progress: progress, scale: scale),
                isTapPressed: isTapPressed,
                showsHover: showsHover
            )
            if #available(macOS 26.0, *), pillUsesGlass, let glass = theme.chipPillGlass {
                // The glass itself never changes per frame; only the lift over it animates.
                shape
                    .fill(Color.clear)
                    .glassEffect(.regular.tint(glass.tint.color).interactive(false), in: shape)
                    .overlay(shape.fill(DockTint(base: glass.hoverLift.base,
                                                 opacity: glass.hoverLift.opacity * Double(progress)).color))
            } else {
                shape
                    .fill(theme.effectiveChipPillFill.color(emphasisProgress: Double(progress)))
                    .overlay(
                        shape.strokeBorder(
                            theme.chipPillRimStyle(emphasisProgress: Double(progress)),
                            lineWidth: 0.5
                        )
                    )
            }
        }
        .animation(.easeInOut(duration: 0.18), value: showsHover)
    }

    private var multiWindowChip: some View {
        // 图标恒为原色（不按状态淡化，owner 2026-08-02）；「在不在桌面上」只由标题颜色表达。
        let titleColor: Color = effectiveIsOnDesktop ? theme.labelActive.color : theme.effectiveLabelInactive.color
        let capturedDisplayTitle = displayTitle
        let capturedFullTitle = fullTitle
        let cardWidth = ChipPillMetrics.width(title: capturedDisplayTitle, scale: scale, sizing: labelSizing)
            + 2 * ChipPillMetrics.titledCardInset * scale
        return Group {
            if labelSizing.isFixed {
                fixedChip(title: capturedDisplayTitle, color: titleColor, cardWidth: cardWidth)
            } else {
                automaticChip(capturedDisplayTitle, titleColor: titleColor)
            }
        }
        .chipQuietHoverScale(quietHoverFeedback, cardWidth: cardWidth, scale: scale)
        .chipPressScale(isTapPressed)
        // 同 bareIconChip：悬停与气泡都归任务条那块整条跟踪区，这里只照着 `isHovered` 画。
        .contentShape(Rectangle())
        .onChange(of: isHovered) { recordHoverEvent($0) }
        .onTapGesture {
            runtime.toggle(windowID: item.actionWindowID)
        }
        .chipPressGesture(
            isPressed: $isTapPressed,
            pulseNonce: pulseNonce,
            onEvent: recordPressEvent
        )
        .nativeContextMenu { buildChipMenu() }
        // 标签在 140pt 处截断，而这张卡上的标题还去掉了应用名后缀——完整标题只剩这一个出口。
        // （悬停气泡不算：它显示的是应用名，而且新装用户默认是 `.quiet`、根本没有气泡。）
        .help(capturedFullTitle)
    }

    private func automaticChip(_ capturedDisplayTitle: String, titleColor: Color) -> some View {
        let metrics = ChipHoverVisual.resolve(progress: 0, scale: scale)
        let pill = HStack(spacing: ChipPillMetrics.iconSpacing * scale) {
            appIcon(size: metrics.pillIconSize)
                .frame(width: ChipPillMetrics.iconSlot * scale, height: ChipPillMetrics.iconSlot * scale)
                // 未读角标（2026-08-23 起常规区的卡也画）：压在药丸里那枚小图标的右上角，按
                // `titledCardBadgeScale` 缩一档——16pt 的角标盖在 22pt 的图标上太满。
                // 同样挂在两个缩放之前，随悬停 / 按压 / 档位一起动。
                .overlay(alignment: .topTrailing) {
                    if let badgeText {
                        ChipBadgeView(text: badgeText, scale: scale * ChipPillMetrics.titledCardBadgeScale)
                    }
                }
            titleLabel(capturedDisplayTitle, color: titleColor)
        }
        .padding(.horizontal, ChipPillMetrics.horizontalPadding * scale)
        .frame(height: metrics.pillHeight)
        .background(pillEmphasisBackground)

        return VStack(spacing: 0) {
            Spacer(minLength: 0)
            pill
                .frame(height: ChipPillMetrics.boxHeight * scale, alignment: .top)
            Spacer(minLength: 0)
        }
        .frame(height: ChipPillMetrics.chipHeight * scale)
        // Front-window bar under the pill, on the same bottom edge as the icon cards' dots. Titled cards
        // have no resting dot, so the bar grows out of nothing; the carrier bitmap leaves it out
        // like the dot (see `isDragCarrierSnapshot`). Placed before the scale modifiers so it moves
        // with the pill (size-tiers rule).
        .overlay(alignment: .bottom) {
            if !isDragCarrierSnapshot {
                Capsule()
                    .fill(theme.runningDot.color)
                    .frame(width: isFrontWindow ? ChipPillMetrics.frontWindowBarWidth * scale : 0,
                           height: ChipPillMetrics.frontWindowBarHeight * scale)
                    .opacity(isFrontWindow ? 1 : 0)
                    .padding(.bottom, ChipPillMetrics.runningDotBottomPadding * scale)
                    .animation(.easeInOut(duration: ChipPillMetrics.frontWindowBarAnimation), value: isFrontWindow)
            }
        }
        .padding(.horizontal, ChipPillMetrics.titledCardInset * scale)
    }

    private func fixedChip(title: String, color: Color, cardWidth: CGFloat) -> some View {
        let fixed = FixedLabelLayout(labelSizing.width)
        let progress = fixed.collapse
        let iconSize = fixed.iconSize * scale
        let iconCenter = fixed.iconCenter
        let plate = fixed.plate
        let badgeScale = ChipPillMetrics.titledCardBadgeScale

        return Color.clear
            .frame(width: cardWidth, height: ChipPillMetrics.chipHeight * scale)
            .overlay {
                if plate > 0 {
                    pillEmphasisBackground
                        .frame(width: cardWidth - 2 * ChipPillMetrics.titledCardInset * scale,
                               height: ChipPillMetrics.boxHeight * scale)
                        .opacity(Double(plate))
                }
            }
            .overlay(alignment: .leading) {
                appIcon(size: iconSize)
                    .overlay(alignment: .topTrailing) {
                        if let badgeText {
                            ChipBadgeView(text: badgeText, scale: scale * (badgeScale + (1 - badgeScale) * progress))
                                .offset(y: -((ChipPillMetrics.chipHeight - ChipPillMetrics.bareIconSlot) / 2) * progress * scale)
                        }
                    }
                    .offset(x: iconCenter * scale - iconSize / 2)
            }
            .overlay(alignment: .leading) {
                FixedWindowTitle(title: title, color: color, scale: scale,
                                 sizing: labelSizing, chipID: item.id)
            }
            .overlay(alignment: .bottom) {
                if !isDragCarrierSnapshot {
                    Capsule()
                        .fill(theme.runningDot.color)
                        .frame(width: (isFrontWindow ? ChipPillMetrics.frontWindowBarWidth : ChipPillMetrics.runningDotSize * progress) * scale,
                               height: (isFrontWindow ? ChipPillMetrics.frontWindowBarHeight : ChipPillMetrics.runningDotSize) * scale)
                        .opacity(isFrontWindow ? 1 : (showRunningDot ? Double(progress) : 0))
                        .padding(.bottom, ChipPillMetrics.runningDotBottomPadding * scale)
                        .animation(.easeInOut(duration: ChipPillMetrics.frontWindowBarAnimation), value: isFrontWindow)
                }
            }
    }

    private func titleLabel(_ title: String, color: Color) -> some View {
        WindowChipTitleLabel(title: title, color: color, scale: scale, sizing: labelSizing, chipID: item.id)
    }

    // MARK: - Shared Icon

    private var iconLookupKey: String {
        if SelfSettingsWindow.isSettingsWindow(item) {
            return Bundle.main.bundleIdentifier ?? DockWindowEligibilityPolicy.selfBundleIdentifier
        }
        return item.bundleIdentifier ?? item.appID
    }

    private func appIcon(size: CGFloat) -> some View {
        Image(nsImage: AppIconResolver.icon(for: iconLookupKey, points: size,
                                             displayScale: displayScale, colorScheme: colorScheme,
                                             allowsRendering: !isTaskbarLayoutChanging))
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size / 4, style: .continuous))
            // 我们**不额外加**外投影（owner 2026-08-19）：加过的那层是净多出来的，
            // 条上量到图标正下方比两侧空隙暗 18–24。中转格方块、文件夹封面同此。
            //
            // ⚠️ 这里原先还写着「实测 macOS 图标资源自己不投影，主体下方 alpha 恰好 0」——
            // **那条是错的，2026-08-20 已证伪**：它只量了图标正下方一条线，而素材自带的那圈
            // 阴影在**四周**。逐像素实测（预览的图标，32pt）：本体外侧约 5px 是半透明纯黑，
            // alpha 从 0.004 一路升到 0.102，亮度恒为 0。数据与教训见
            // `Docs/Archive/Engineering/24-guardrail-provenance.md`。
            // 所以静息时图标四周那圈暗边是**苹果画在素材里的**，不是我们画的。
    }

    // MARK: - Context Menu

    // 可打断（2026-06-13）：菜单项不再按 pending 置灰；显隐类动作随时可点
    //（乐观 overlay 保证一致性），close / quit 的防重入由 runtime.trigger 兜底。
    // 状态分支读 effectiveStatus，刚点过最小化立刻右键也能看到「还原」。
    private var isFinderChip: Bool { FinderTaskbarPolicy.isFinder(item.bundleIdentifier) }

    /// Native AppKit menu rebuilt fresh on each right-click (captures live runtime
    /// + store + optimistic state). See AppMenuFragments for why this isn't SwiftUI.
    private func buildChipMenu() -> NSMenu {
        if SelfSettingsWindow.isSettingsWindow(item) {
            return buildSelfSettingsMenu()
        }
        let menu = NSMenu()
        let bid = item.bundleIdentifier
        // 窗口列表最前（仅应用级入口；次序见 Docs/27 2026-08-24）：✓ 前台窗，◇ 已最小化。
        // 只读快照——菜单在右键瞬间同步构建，这条路径上不做任何 AX。
        if showsWindowListInMenu, let listBid = bid {
            AppMenuBuilder.appendWindowList(
                to: menu,
                entries: WindowListMenuPlan.entries(
                    snapshot: runtime.snapshot,
                    bundleID: listBid,
                    fallbackTitle: AppDisplayNameResolver.displayName(for: listBid)
                ),
                activate: { runtime.activate(windowID: $0) }
            )
        }
        // 最近项置顶：Finder 显示「最近使用的文件夹」（FXRecentFolders），其余 app 显示「最近使用的文件」。
        if isFinderChip {
            AppMenuBuilder.appendFinderRecentFolders(to: menu)
        } else {
            AppMenuBuilder.appendRecentDocuments(to: menu, bundleID: bid)
        }
        if item.isAppLevelFallback {
            if isFinderChip { AppMenuBuilder.appendFinderItems(to: menu) }
            if effectiveStatus == "hidden" {
                menu.addItem(ClosureMenuItem(String(localized: "Show")) { runtime.activate(windowID: item.actionWindowID) })
            } else {
                menu.addItem(ClosureMenuItem(String(localized: "Hide")) { runtime.hide(windowID: item.actionWindowID) })
            }
            // 成员项在前、退出恒为末项——与下面的窗口卡片分支保持一致。
            appendMembershipItems(to: menu)
            menu.addItem(.separator())
            AppMenuBuilder.appendQuitItems(to: menu, bundleID: bid) {
                runtime.quit(windowID: item.actionWindowID)
            }
        } else {
            if isFinderChip { AppMenuBuilder.appendFinderItems(to: menu) }
            menu.addItem(ClosureMenuItem(String(localized: "New Window")) { runtime.newWindow(windowID: item.actionWindowID) })
            if effectiveStatus == "minimized" {
                menu.addItem(ClosureMenuItem(String(localized: "Restore")) { runtime.activate(windowID: item.actionWindowID) })
            } else {
                menu.addItem(ClosureMenuItem(String(localized: "Minimize")) { runtime.minimize(windowID: item.actionWindowID) })
            }
            if effectiveStatus == "hidden" {
                menu.addItem(ClosureMenuItem(String(localized: "Show")) { runtime.activate(windowID: item.actionWindowID) })
            } else {
                menu.addItem(ClosureMenuItem(String(localized: "Hide App")) { runtime.hide(windowID: item.actionWindowID) })
            }
            appendMembershipItems(to: menu)
            menu.addItem(.separator())
            // 整组关闭（2026-06-14）：标签组的「关闭窗口」关掉组内每个标签；
            // 普通窗口 memberWindowIDs == [id]，行为不变。
            menu.addItem(ClosureMenuItem(String(localized: "Close Window")) {
                for wid in item.memberWindowIDs { runtime.close(windowID: wid) }
            })
            AppMenuBuilder.appendQuitItems(to: menu, bundleID: bid) {
                runtime.quit(windowID: item.actionWindowID)
            }
        }
        return menu
    }

    private func buildSelfSettingsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if effectiveStatus == "minimized" {
            menu.addItem(ClosureMenuItem(String(localized: "Restore")) {
                runtime.activate(windowID: item.actionWindowID)
            })
        } else {
            let minimizeItem = ClosureMenuItem(String(localized: "Minimize")) {
                runtime.minimize(windowID: item.actionWindowID)
            }
            minimizeItem.isEnabled = item.canMinimize
                && (runtime.selfSettingsActions?.canMinimize() ?? item.canMinimize)
            menu.addItem(minimizeItem)
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(String(localized: "Close Window")) {
            runtime.close(windowID: item.actionWindowID)
        })
        return menu
    }

    /// Kept membership conversions go through the controller. Messaging remains
    /// mutually exclusive with kept membership. 收纳（进抽屉）不给菜单入口——
    /// 唯一路径是拖拽到胶囊/抽屉（owner 2026-07-10：右键只留「在程序坞中保留」与消息标记）。
    private func appendMembershipItems(to menu: NSMenu) {
        guard let bid = item.bundleIdentifier else { return }
        let items = LauncherMembershipItem.items(
            surface: .strip,
            bundleID: bid,
            isKept: keptAppStore.contains(bid),
            isMessaging: messagingStore.contains(bid),
            controller: appMembershipController
        )
        guard !items.isEmpty else { return }
        menu.addItem(.separator())
        for descriptor in items {
            menu.addItem(AppMenuBuilder.membershipItem(descriptor))
        }
    }

    // MARK: - Helpers

    /// 卡上渲染的标签（投影层算好的 `labelTitle`）。
    ///
    /// **这一个字符串同时喂三处**——渲染的 `Text`、`ChipPillMetrics.width(title:scale:)` 派生的
    /// `chipQuietHoverScale`、以及 `ChipPillMetrics.pillRect` 算出的气泡锚点。任何一处改回
    /// `fullTitle`，悬停缩放上限和气泡尾巴就锚在一个不存在的宽度上。
    private var displayTitle: String { labelTitle }

    /// 未截短的完整标题，只给系统 tooltip 用：纯图标卡不显示任何文字，截短了应用名就哪儿都看不到。
    private var fullTitle: String {
        if SelfSettingsWindow.isSettingsWindow(item) {
            return SelfSettingsWindow.displayTitle(appName: AppDelegate.localizedDisplayName)
        }
        return WindowDisplayTitle.resolve(rawTitle: item.title, fallbackName: appName)
    }

    private var appName: String {
        let name = item.bundleIdentifier.map(AppDisplayNameResolver.displayName(for:)) ?? item.appID
        return WindowDisplayTitle.resolve(rawTitle: nil, fallbackName: name)
    }
}
