import AppKit
import OSLog
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Drawer Capsule Button

struct DrawerCapsuleButton: View {
    @Environment(\.isTaskbarLayoutChanging) private var isTaskbarLayoutChanging
    @EnvironmentObject var runtime: AppRuntime
    @EnvironmentObject var drawerStore: DrawerStore
    @EnvironmentObject var keptAppStore: KeptAppStore
    @EnvironmentObject var messagingStore: MessagingAppStore
    @EnvironmentObject var runningApplicationStore: RunningApplicationStore
    @EnvironmentObject var drawerOrderStore: DrawerOrderStore
    @EnvironmentObject var settingsStore: AppSettingsStore
    /// 拖卡进抽屉的投放反馈：手指压在投放区时胶囊放大 + 高亮描边。
    @EnvironmentObject var dragController: DragController
    @Environment(\.colorScheme) private var colorScheme
    private var theme: DockThemeTokens { .resolved(for: colorScheme) }
    /// 右键胶囊 → 弹钨极菜单。胶囊是设置的**主要后路入口**：它恒在、位置固定、尺寸等于面板高度，
    /// 而且是钨极自己的部件（不属于任何 app），不像任务条底板那样只剩几条缝可点。
    var onRequestTaskbarMenu: (NSEvent, NSView) -> Void = { _, _ in }
    /// 底板走不走原生 Liquid Glass。**显式传入、无默认值**（同 `scale` / `hoverStyle`）——
    /// 胶囊是另一棵长期存活的 hosting 根视图，漏传就会出现「条是玻璃、紧挨着的胶囊还是
    /// 毛玻璃」这种一眼可见的不一致。
    let usesLiquidGlass: Bool
    let capsuleSurfaceID: String
    let isDrawerOpen: () -> Bool
    /// Toggles the full drawer: the bottom-trailing cell, any cell that holds no app, and every
    /// cell in drawer-button mode (`DrawerCapsuleInteraction`).
    let action: () -> Void
    /// An app cell dispatched an "open" (launch / unhide): an open drawer closes, exactly as
    /// after a tap inside it. No default — an omission would leave the drawer open.
    let onPrimaryAction: () -> Void
    /// App bundles dropped from outside onto the capsule (`DrawerAppDropReceiver`).
    /// No default — an omission would compile into a capsule that silently refuses them.
    let onDropApplications: ([URL]) -> Void
    /// An app dragged from outside entered / left the capsule: the coordinator's spring-load
    /// (`ExternalDragSpringLoad`). No default — an omission would compile into a capsule that
    /// lights up but never opens the drawer.
    let onExternalDragHover: (Bool) -> Void

    /// Cells are numbered row-major, 0...3; the last one is the expand cell.
    @State private var hoveredCell: Int?
    /// Press feedback per cell: a pure view-level signal, never fed to planner / frontmost.
    @State private var pressedCell: Int?
    /// An app dragged from outside hovers over the capsule: same feedback as a stash drag.
    @State private var isAppDropTargeted = false
    /// Which page of the drawer the capsule shows; per capsule, so per screen.
    @StateObject private var pager = DrawerCapsulePager()
    @State private var capsuleScreenRect: CGRect = .zero
    @State private var pressCycle = DragCapsulePress()
    /// The cell a release would act on: an app cell's icon lifts like a hovered one, the mini grid
    /// (3) spreads over its well (`catchWell`). Never painted on the hit cell, which reaches past
    /// the visible plate.
    @State private var dropCell: Int?

    private var iconSize: CGFloat { DrawerCapsulePreviewMetrics.iconSize * dockScale }

    /// The carrier bitmap for an app dropped on the capsule: its icon, as the drag image showed it.
    private func externalCarrierSnapshot(application url: URL?, side: CGFloat, at frame: CGRect) -> CarrierSnapshot? {
        guard let url else { return nil }
        let scale = NSScreen.screens.first { $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }?
            .backingScaleFactor ?? 2
        return ChipSnapshotter.iconSnapshot(of: NSWorkspace.shared.icon(forFile: url.path), side: side, scale: scale)
    }

    /// Every visible drawer app in the order the open drawer reads (`DrawerView.visibleMembers`):
    /// drawer order alone, never regrouped by running state, or the capsule pages disagree with
    /// the drawer.
    private var memberIDs: [String] {
        let placements = AppMembershipProjection.drawerMembers(drawerIDs: drawerStore.bundleIDs)
        return AppMembershipProjection.visibleDrawerIDs(
            drawerIDs: drawerOrderStore.reconciled(members: placements),
            keptIDs: keptAppStore.bundleIDs,
            runningIDs: runningApplicationStore.runningBundleIDs
        )
    }

    private var capsuleSide: CGFloat { settingsStore.dockPanelHeight.metrics.capsuleWidth }

    /// 胶囊是**另一棵**长期存活的 NSHostingView 根视图，必须自己观察同一个 store，
    /// 否则换档时任务条变了、胶囊里的四宫格还停在旧尺寸。
    private var dockScale: CGFloat { settingsStore.dockPanelHeight.scale }

    private var showsDropFeedback: Bool { dragController.isOverStashZone || isAppDropTargeted }

    /// While a card is dragged, hover gives way to the drop feedback (the drag wins).
    private var hoverEnabled: Bool {
        let ownFlight = dragController.landing?.payload.capsuleSurfaceID == capsuleSurfaceID
        return !isTaskbarLayoutChanging && !ownFlight && pager.reflowFrom.isEmpty
            && (dragController.draggingPayload == nil || dragController.hoverFrozen)
    }

    private var interaction: DrawerCapsuleInteraction {
        DrawerCapsuleInteraction(alwaysOpensDrawer: settingsStore.drawerCapsuleAlwaysOpensDrawer)
    }

    var body: some View {
        let ids = memberIDs
        let pageCount = DrawerCapsulePaging.pageCount(memberCount: ids.count)
        let page = DrawerCapsulePaging.clampedPage(pager.page, pageCount: pageCount)
        // Clicks, hover and press follow the page nearest to what is on screen, which differs from
        // the resting page while a trackpad gesture holds the capsule on its neighbour.
        let hitPage = DrawerCapsulePaging.hitPage(page: pager.page, drag: pager.drag, pageCount: pageCount)
        let apps = DrawerCapsulePaging.apps(page: hitPage, members: ids)
        return ZStack {
            DockPanelBackdrop(theme: theme,
                              cornerRadius: DockShape.panelCornerRadius * dockScale,
                              usesLiquidGlass: usesLiquidGlass,
                              matchesDockRefraction: true)

            // Hover and press feedback move only the cell under the pointer (in drawer-button mode
            // the whole grid); the outer frame (backdrop + rim) stays still — growing the plate is
            // the stash drop's feedback.
            if ids.isEmpty {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 20 * dockScale, weight: .medium))
                    .foregroundStyle(theme.capsuleGlyph.color)
                    .cellFeedback(hovered: hoverEnabled && hoveredCell != nil, pressed: pressedCell != nil,
                                  hoverScale: interaction.hasAppCells
                                      ? DrawerCapsulePreviewMetrics.hoverScale
                                      : DrawerCapsuleInteraction.wholeGridHoverScale,
                                  pressScale: interaction.hasAppCells
                                      ? ChipPressDecision.pressedScale
                                      : DrawerCapsuleInteraction.wholeGridPressScale)
            } else {
                pagedPreview(ids: ids, pageCount: pageCount, page: page, hitPage: hitPage)
            }
        }
        .dockPanelRim(cornerRadius: DockShape.panelCornerRadius * dockScale,
                      style: theme.panelRimStyle,
                      lineWidth: theme.panelRimLineWidth,
                      usesLiquidGlass: usesLiquidGlass)
        // 拖卡悬到胶囊上：**微微发光 + 极轻微放大**（去掉原来生硬的白圈描边,owner 2026-06-21）。
        // The glow is a sibling beside the glass, never a `.shadow` around it: even a clear,
        // zero-radius shadow lands as a CALayer shadow on the glass's host layer, the suspected
        // cause of the milky capsule on macOS 26. Inside the scale, so the halo grows with the plate.
        .overlay(dropGlow(cornerRadius: DockShape.panelCornerRadius * dockScale))
        .scaleEffect(showsDropFeedback ? 1.04 : 1.0)
        .animation(.easeInOut(duration: DrawerAnimation.duration), value: showsDropFeedback)
        .dockShadow(theme.stripShadow,
                    visible: DockLiquidGlassConfiguration.stripShadowVisible(
                        usesLiquidGlass: usesLiquidGlass,
                        usesSystemVariant: DockGlassPresentation.usesSystemVariant))
        // After the scale, so the hover zoom never moves the zone; inside the shadow padding, so
        // the zone is the visible capsule + tolerance — the strip→capsule stash zone.
        .overlay(DrawerAppDropReceiver(
            screenZone: nil,
            onHoverChange: { over in
                isAppDropTargeted = over
                onExternalDragHover(over)
            },
            // The capsule only takes and lands first; nothing makes way on it.
            onHoverLocation: { _ in },
            // The drag image stays the source's over the capsule.
            dragImage: nil,
            onDropApplications: { urls, _, landing in
                // Sucked into the capsule like a bar card released on it, from the icon let go — up
                // before anything re-renders, as in the drawer.
                if let landing {
                    let square = min(landing.screenFrame.width, landing.screenFrame.height)
                    let frame = CGRect(x: landing.screenFrame.midX - square / 2, y: landing.screenFrame.midY - square / 2,
                                       width: square, height: square)
                    dragController.beginExternalLanding(
                        payload: DragPayload(source: .drawer, id: landing.bundleID, bundleID: landing.bundleID,
                                             item: nil, visualKind: .drawerIcon, canExternalDrop: true),
                        snapshot: externalCarrierSnapshot(
                            application: urls.first { Bundle(url: $0)?.bundleIdentifier == landing.bundleID },
                            side: square, at: frame),
                        fromScreenRect: frame, kind: .stash)
                }
                // On the next turn, as in the drawer: the carrier shows only once this turn ends.
                DispatchQueue.main.async { onDropApplications(urls) }
            }
        ).padding(-DrawerAppDrop.capsuleTolerance))
        .padding(PanelCoordinator.shadowPadding)
        .background(ScreenRectReader { rect in
            capsuleScreenRect = rect
            dragController.capsuleGeometryChanged(surfaceID: capsuleSurfaceID)
        })
        // The hit cells split the whole padded frame into quadrants, so each target is as large
        // as the capsule allows and reaches the screen edge.
        .overlay(hitGrid(apps: apps))
        .coordinateSpace(name: "capsule")
        // Takes scroll events only (see `DrawerCapsuleScrollView.hitTest`); clicks fall through.
        .overlay(DrawerCapsuleScrollReceiver(enabled: !isTaskbarLayoutChanging && dragController.draggingPayload == nil
                                            && pageCount > 1 && interaction.pagesByScroll) { event in
            dragController.completeCapsuleLanding(surfaceID: capsuleSurfaceID)
            pager.finishReflow()
            // Turning paging off ends a live gesture through this handler (`finishTracking`), and
            // its release must not settle on a later page.
            guard interaction.pagesByScroll else {
                pager.showFirstPage(pageCount: pageCount)
                return
            }
            switch event {
            case .step(let direction): pager.step(direction, pageCount: pageCount)
            case .drag(let points): pager.drag(points: points, side: capsuleSide)
            case .dragEnded: pager.endDrag(pageCount: pageCount)
            }
        })
        // The three slots are worth their fixed places: once the pointer has left, the capsule
        // goes back to the first page.
        .onChange(of: hoveredCell == nil) { away in
            pager.pointerAway = away
        }
        // Drawer-button mode cannot turn pages, so every screen's capsule goes home at once.
        .onChange(of: interaction.pagesByScroll) { pages in
            if !pages { pager.showFirstPage(pageCount: pageCount) }
        }
        .onChange(of: ids) { current in
            guard let payload = dragController.draggingPayload, payload.source == .capsule,
                  payload.capsuleSurfaceID == capsuleSurfaceID, !current.contains(payload.id) else { return }
            DispatchQueue.main.async {
                guard let active = dragController.draggingPayload, active.source == .capsule,
                      active.id == payload.id, active.capsuleSurfaceID == capsuleSurfaceID,
                      !memberIDs.contains(active.id) else { return }
                dragController.cancelDrag()
            }
        }
        .onChange(of: dragController.carrierArmed) { armed in
            if armed && pressCycle.hasDragged { pressedCell = nil }
        }
        .onReceive(dragController.pointerMoves) { point in
            guard dragController.activeCapsuleSurfaceID == capsuleSurfaceID,
                  let payload = dragController.draggingPayload, payload.source == .capsule else { return }
            guard let input = capsuleInput() else {
                dropCell = nil
                return
            }
            let result = DragCapsuleDrop.resolve(id: payload.id, point: point, input: input)
            let next: Int?
            switch result.action {
            case .swap: next = result.targetSlot
            case .endVisible, .endHidden: next = 3
            case .cancel, .returnToSource: next = nil
            }
            if dropCell != next { dropCell = next }
        }
        .onReceive(dragController.carrierClicks) { payload in
            guard payload.source == .capsule, payload.capsuleSurfaceID == capsuleSurfaceID else { return }
            activate(payload.bundleID)
        }
        .onDisappear { dragController.capsuleSurfaceWillHide(capsuleSurfaceID) }
        // MenuHostNSView takes only right / Control-clicks and lets left clicks through to the
        // cells above, so a right click anywhere on the capsule is the Tungsten menu — the
        // settings fallback entry keeps the whole capsule.
        .overlay(NativeMenuHost(popUpHandler: onRequestTaskbarMenu))
    }

    /// The stash drop glow: a blurred plate-shaped fill masked to the outside of the plate, so
    /// nothing is drawn over the glass. Always in the tree and faded by opacity — toggling it in
    /// and out would rebuild the glass beside it.
    private func dropGlow(cornerRadius: CGFloat) -> some View {
        let blurRadius: CGFloat = 5
        return RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(theme.capsuleStashGlow.color)
            .blur(radius: blurRadius)
            .mask {
                DrawerCapsuleGlowMask(cornerRadius: cornerRadius, outset: blurRadius * 3)
                    .fill(style: FillStyle(eoFill: true))
            }
            .opacity(showsDropFeedback ? 1 : 0)
            .allowsHitTesting(false)
    }

    // MARK: Preview

    /// Every app is one icon that lives through the whole scroll and is posed by the position
    /// (`DrawerCapsulePaging.pose`): turning forward, the mini icons grow and travel onto the three
    /// app cells, replacing the apps there, and the next ones grow into the mini grid. Nothing is
    /// clipped and nothing fades.
    private func pagedPreview(ids: [String], pageCount: Int, page: Int, hitPage: Int) -> some View {
        let side = capsuleSide
        let position = DrawerCapsulePaging.displayedPosition(page: page, drag: pager.drag, pageCount: pageCount)
        let hitApps = DrawerCapsulePaging.apps(page: hitPage, members: ids).count
        let expandActive = { (cell: Int?) in cell.map { $0 >= hitApps } == true }
        let appSlots = DrawerCapsulePreviewMetrics.appSlots
        let cellsLive = interaction.hasAppCells
        // Past the last app the expand cell stays empty (no glyph) and still opens the drawer.
        return ZStack {
            catchWell(active: ids.indices.contains {
                DrawerCapsulePaging.isCatching(index: $0, position: position, dropCell: dropCell, memberCount: ids.count)
            })
            ForEach(Array(ids.enumerated()), id: \.element) { index, id in
                // Press goes to the icons the click page holds: an app cell dips its own app, the
                // expand cell (or an app-less cell) the whole mini grid. Hover follows the same
                // split but is resolved by `DrawerCapsuleFlow`, against what is on screen.
                let slot = index - hitPage * appSlots
                let isApp = (0..<appSlots).contains(slot)
                let isMini = (appSlots..<DrawerCapsulePreviewMetrics.limit).contains(slot)
                capsuleIcon(id, launching: isApp && runtime.launchingBundleIDs.contains(id))
                    .chipPressScale(cellsLive && (isApp ? pressedCell == slot : isMini && expandActive(pressedCell)))
                    .opacity(isHidden(id) ? 0 : 1)
                    .modifier(DrawerCapsuleFlow(index: index, position: position, side: side, unit: dockScale,
                                                hoveredCell: dropCell ?? (hoverEnabled && cellsLive && !isHoverHeld(id) ? hoveredCell : nil),
                                                dropCell: dropCell,
                                                memberCount: ids.count, oldPose: pager.reflowFrom[id],
                                                reflowProgress: pager.reflowProgress))
            }
        }
        .frame(width: side, height: side)
        // Drawer-button mode: the four cells answer as one, so the grid lifts and dips as a whole.
        .cellFeedback(hovered: !cellsLive && hoverEnabled && hoveredCell != nil,
                      pressed: !cellsLive && pressedCell != nil,
                      hoverScale: DrawerCapsuleInteraction.wholeGridHoverScale,
                      pressScale: DrawerCapsuleInteraction.wholeGridPressScale)
    }

    /// The plate behind the spread mini icons. Always in the tree and faded, like `dropGlow`.
    private func catchWell(active: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: DrawerCapsulePreviewMetrics.catchWellCornerRadius * dockScale,
                                     style: .continuous)
        let size = DrawerCapsulePreviewMetrics.catchWellSize * dockScale
        let center = capsuleSide / 2 + DrawerCapsulePreviewMetrics.catchCenter * dockScale
        return shape
            .fill(theme.capsuleCatchWell.color)
            .frame(width: size, height: size)
            .scaleEffect(active ? 1 : 0.7)
            .opacity(active ? 1 : 0)
            .animation(DrawerCapsuleCatchAnimation.curve(active: active), value: active)
            .position(x: center, y: center)
            .zIndex(-1)
            .allowsHitTesting(false)
    }

    // MARK: Hit cells

    private func hitGrid(apps: [String]) -> some View {
        let columns = DrawerCapsulePreviewMetrics.columns
        return VStack(spacing: 0) {
            ForEach(0..<columns, id: \.self) { row in
                HStack(spacing: 0) {
                    ForEach(0..<columns, id: \.self) { column in
                        let index = row * columns + column
                        hitCell(index, bundleID: index < apps.count ? apps[index] : nil)
                    }
                }
            }
        }
    }

    private func hitCell(_ index: Int, bundleID: String?) -> some View {
        let isLaunching = bundleID.map { runtime.launchingBundleIDs.contains($0) } ?? false
        // Mid-turn an app slot shows the leaving and the arriving page at once, whatever the
        // arriving page holds there (an app or nothing): a click then would be a guess. Gated by
        // slot, not by content; the expand cell never changes meaning and stays live.
        let isMidTurn = index < DrawerCapsulePreviewMetrics.appSlots && pager.isTurning
        return Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { hovering in
                guard !dragController.hoverFrozen else { return }
                if hovering { hoveredCell = index } else if hoveredCell == index { hoveredCell = nil }
            }
            .onTapGesture {
                guard !pressCycle.hasDragged else { return }
                switch interaction.tap(bundleID: bundleID, isMidTurn: isMidTurn) {
                case .openApp(let id): activate(id)
                case .toggleDrawer: action()
                case .ignore: break
                }
            }
            // A tap that is a no-op (an app cell during its launch session or a turn) gets no
            // press feedback either.
            .chipPressGesture(
                isPressed: Binding(
                    get: { pressedCell == index },
                    set: { pressed in
                        guard !dragController.hoverFrozen else { return }
                        guard !pressed || !pressCycle.hasDragged else { return }
                        if pressed { pressedCell = index } else if pressedCell == index { pressedCell = nil }
                    }),
                isEnabled: interaction.pressEnabled(isLaunching: isLaunching, isMidTurn: isMidTurn)
            )
            .modifier(DrawerCapsuleContact(onDown: {
                pressCycle.begin()
                guard let id = bundleID, canBegin(index, id: id), let input = capsuleInput() else { return }
                let rect = input.geometry.iconRect(slot: index)
                dragController.prepareCandidate(payloadID: id, source: .capsule, capsuleSurfaceID: capsuleSurfaceID,
                                                sourceScreenRect: rect,
                                                snapshot: capsuleSnapshot(id))
            }, onUp: {
                if let id = bundleID { dragController.clearCandidate(payloadID: id) }
            }))
            .simultaneousGesture(DragGesture(minimumDistance: 8, coordinateSpace: .named("capsule"))
                .onChanged { value in
                    guard !pressCycle.hasDragged, let id = bundleID, canBegin(index, id: id),
                          let input = capsuleInput(), dragController.draggingPayload == nil else { return }
                    pressCycle.consume()
                    let rect = input.geometry.iconRect(slot: index)
                    let start = CGPoint(x: capsuleScreenRect.minX + value.startLocation.x,
                                        y: capsuleScreenRect.maxY - value.startLocation.y)
                    let pose = DragCarrierGeometry.PickUpPose(
                        scale: (hoveredCell == index ? DrawerCapsulePreviewMetrics.hoverScale : 1)
                            * (pressedCell == index ? ChipPressDecision.pressedScale : 1), dy: 0)
                    dragController.beginDrag(
                        payload: DragPayload(source: .capsule, id: id, bundleID: id, item: nil,
                                             visualKind: .drawerIcon, canExternalDrop: false,
                                             capsuleSurfaceID: capsuleSurfaceID),
                        capsuleSession: DragController.CapsuleSession(
                            surfaceID: capsuleSurfaceID, input: { capsuleInput() },
                            began: { pager.returnPaused = true },
                            commit: { result in
                                if result.changesOrder { pager.reflow(from: result.oldVisible) }
                                drawerOrderStore.applyCapsuleDrop(result)
                                dropCell = nil
                            },
                            ended: {
                                pager.finishReflow()
                                dropCell = nil
                                pressedCell = nil
                                // Hover events are not reliable while the button is down.
                                hoveredCell = cellUnderPointer()
                                pager.pointerAway = hoveredCell == nil
                                pager.returnPaused = false
                            }),
                        startScreenLocation: NSEvent.mouseLocation,
                        grabOffset: CGSize(width: rect.midX - start.x, height: start.y - rect.midY),
                        sourceScreenRect: rect, pose: pose, snapshot: capsuleSnapshot(id))
                    if dragController.carrierArmed { pressedCell = nil }
                }
                .onEnded { _ in
                    guard dragController.draggingPayload?.capsuleSurfaceID == capsuleSurfaceID else { return }
                    dragController.endDrag(at: NSEvent.mouseLocation)
                })
            .help(interaction.hasAppCells ? bundleID.map { AppDisplayNameResolver.displayName(for: $0) } ?? "" : "")
    }

    private func cellUnderPointer() -> Int? {
        let point = NSEvent.mouseLocation
        guard capsuleScreenRect.contains(point) else { return nil }
        return (point.y < capsuleScreenRect.midY ? 2 : 0) + (point.x >= capsuleScreenRect.midX ? 1 : 0)
    }

    private func canBegin(_ cell: Int, id: String) -> Bool {
        let visible = memberIDs
        let page = DrawerCapsulePaging.clampedPage(pager.page, pageCount: DrawerCapsulePaging.pageCount(memberCount: visible.count))
        let index = page * 3 + cell
        return DragCapsuleDrop.canBegin(cell: cell, hasApp: visible.indices.contains(index) && visible[index] == id,
                                 alwaysOpensDrawer: !interaction.hasAppCells,
                                 drawerOpen: isDrawerOpen(), launching: runtime.launchingBundleIDs.contains(id),
                                 resting: pager.isResting && !isTaskbarLayoutChanging)
    }

    private func capsuleInput() -> DragCapsuleDrop.Input? {
        guard capsuleScreenRect.width > 0 else { return nil }
        let visible = memberIDs
        let page = DrawerCapsulePaging.clampedPage(pager.page, pageCount: DrawerCapsulePaging.pageCount(memberCount: visible.count))
        let rect = capsuleScreenRect.insetBy(dx: PanelCoordinator.shadowPadding, dy: PanelCoordinator.shadowPadding)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) }) else { return nil }
        return DragCapsuleDrop.Input(members: drawerOrderStore.reconciled(members: drawerStore.bundleIDs),
                                     visible: visible, page: page,
                                     geometry: .init(visibleRect: rect, hitRect: rect,
                                                     screenRect: screen.frame, scale: dockScale))
    }

    private func capsuleIcon(_ id: String, launching: Bool = false) -> some View {
        DrawerCapsuleAppIcon(bundleID: id, size: iconSize,
                             bounceHeight: DrawerCapsulePreviewMetrics.bounceHeight * dockScale,
                             isLaunching: launching)
    }

    private func capsuleSnapshot(_ id: String) -> CarrierSnapshot? {
        ChipSnapshotter.snapshot(of: capsuleIcon(id).environment(\.colorScheme, colorScheme),
                                screenPoint: CGPoint(x: capsuleScreenRect.midX, y: capsuleScreenRect.midY))
    }

    private func isHidden(_ id: String) -> Bool {
        guard dragController.activeCapsuleSurfaceID == capsuleSurfaceID,
              let payload = dragController.hiddenSlotPayload else { return false }
        return payload.source == .capsule && payload.capsuleSurfaceID == capsuleSurfaceID && payload.id == id
    }

    private func isHoverHeld(_ id: String) -> Bool {
        guard let payload = dragController.hoverExemptPayload else { return false }
        return payload.source == .capsule && payload.capsuleSurfaceID == capsuleSurfaceID && payload.id == id
    }

    /// Same default tap as a drawer icon: launch / bring forward / hide when frontmost.
    private func activate(_ bundleID: String) {
        guard !runtime.launchingBundleIDs.contains(bundleID) else { return }
        let finderHasRealWindow = FinderTaskbarPolicy.isFinder(bundleID)
            && StripItem.items(from: runtime.snapshot).contains {
                $0.bundleIdentifier == bundleID && !$0.isAppLevelFallback
            }
        LauncherChip.performDefaultTap(
            bundleID: bundleID,
            isRunning: runningApplicationStore.isRunning(bundleID),
            finderHasRealWindow: finderHasRealWindow,
            launch: { if runtime.beginLaunch(bundleID) { onPrimaryAction() } },
            onOpen: onPrimaryAction
        )
    }
}

private struct DrawerCapsuleContact: ViewModifier {
    let onDown: () -> Void
    let onUp: () -> Void
    @GestureState private var contact = false
    @State private var tracking = false

    func body(content: Content) -> some View {
        content.simultaneousGesture(DragGesture(minimumDistance: 0)
            .updating($contact) { _, active, _ in active = true }
            .onChanged { _ in
                guard !tracking else { return }
                tracking = true
                onDown()
            }
            .onEnded { _ in tracking = false; onUp() })
            .onChange(of: contact) { active in
                if !active { tracking = false }
            }
    }
}

private extension View {
    /// Hover grows the cell in place, press dips it; both settle back exactly.
    func cellFeedback(hovered: Bool,
                      pressed: Bool,
                      hoverScale: CGFloat,
                      pressScale: CGFloat = ChipPressDecision.pressedScale) -> some View {
        scaleEffect(hovered ? hoverScale : 1.0)
            .animation(.easeOut(duration: 0.12), value: hovered)
            .scaleEffect(pressed ? pressScale : 1.0)
            .animation(pressed ? ChipPressAnimation.down : ChipPressAnimation.up, value: pressed)
    }
}

/// The band around the capsule plate: an outset rectangle with the plate cut out (even-odd fill).
private struct DrawerCapsuleGlowMask: Shape {
    let cornerRadius: CGFloat
    let outset: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path(rect.insetBy(dx: -outset, dy: -outset))
        path.addRoundedRect(in: rect,
                            cornerSize: CGSize(width: cornerRadius, height: cornerRadius),
                            style: .continuous)
        return path
    }
}

private enum DrawerCapsuleCatchAnimation {
    static func curve(active: Bool) -> Animation {
        active ? .spring(response: 0.24, dampingFraction: 0.7) : .easeOut(duration: 0.14)
    }
}

/// Places one app's icon by the capsule's position. The position is the animatable value, so a
/// spring between two pages moves the icon along its blend frame by frame.
private struct DrawerCapsuleFlow: ViewModifier, Animatable {
    let index: Int
    var position: CGFloat
    let side: CGFloat
    let unit: CGFloat
    /// Nil while hover is disabled.
    let hoveredCell: Int?
    /// The cell a dragged capsule icon would land on (`DrawerCapsuleButton.dropCell`).
    let dropCell: Int?
    let memberCount: Int
    let oldPose: DrawerCapsulePaging.IconPose?
    var reflowProgress: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(position, reflowProgress) }
        set { position = newValue.first; reflowProgress = newValue.second }
    }

    func body(content: Content) -> some View {
        let pagePose = DrawerCapsulePaging.endPullPose(index: index, position: position, memberCount: memberCount)
            ?? DrawerCapsulePaging.pose(index: index, position: position)
        let pose = oldPose.map { old in
            DrawerCapsulePaging.IconPose(x: old.x + (pagePose.x - old.x) * reflowProgress,
                                        y: old.y + (pagePose.y - old.y) * reflowProgress,
                                        size: old.size + (pagePose.size - old.size) * reflowProgress)
        } ?? pagePose
        // Hover is judged and scaled by the position on screen, so a turn hands it from one icon
        // to the next while neither is lifted. The timed animation only runs when the pointer
        // moves between cells; mid-turn the flag flips where the lift is already zero.
        let catching = DrawerCapsulePaging.isCatching(index: index, position: position,
                                                      dropCell: dropCell, memberCount: memberCount)
        let hovered = !catching && DrawerCapsulePaging.isHovered(index: index, position: position,
                                                                 hoveredCell: hoveredCell, memberCount: memberCount)
        let lift = hovered
            ? 1 + (DrawerCapsulePreviewMetrics.hoverScale - 1) * DrawerCapsulePaging.hoverCalm(position: position)
            : 1
        let page = DrawerCapsulePaging.clampedPage(Int(position.rounded()),
                                                   pageCount: DrawerCapsulePaging.pageCount(memberCount: memberCount))
        let spread = catching
            ? DrawerCapsulePaging.catchOffset(slot: index - page * DrawerCapsulePreviewMetrics.appSlots) : .zero
        // The spread sits inside the pose scale (hence the division), so its timed animation never
        // reaches the pose, which the reflow drives frame by frame.
        let spreadUnit = unit * DrawerCapsulePreviewMetrics.iconSize / DrawerCapsulePreviewMetrics.miniIconSize
        content
            .scaleEffect(lift)
            .animation(.easeOut(duration: 0.12), value: hovered)
            .scaleEffect(catching ? DrawerCapsulePreviewMetrics.catchScale : 1)
            .offset(x: spread.width * spreadUnit, y: spread.height * spreadUnit)
            .animation(DrawerCapsuleCatchAnimation.curve(active: catching), value: catching)
            .scaleEffect(pose.size / DrawerCapsulePreviewMetrics.iconSize)
            .position(x: side / 2 + pose.x * unit, y: side / 2 + pose.y * unit)
            // The later app is always on top: turning forward the arriving icon covers the app it
            // replaces; turning back the leaving one shrinks away over the app coming back.
            .zIndex(Double(index))
            .opacity(pose.size > 0 ? 1 : 0)
    }
}

// MARK: - Capsule Scrolling

enum DrawerCapsuleScrollEvent {
    /// A wheel notch: -1 = previous page, 1 = next.
    case step(Int)
    /// Trackpad travel in points, in the system's content direction.
    case drag(CGFloat)
    case dragEnded
}

struct DrawerCapsuleScrollReceiver: NSViewRepresentable {
    let enabled: Bool
    let onEvent: (DrawerCapsuleScrollEvent) -> Void

    func makeNSView(context: Context) -> DrawerCapsuleScrollView { DrawerCapsuleScrollView() }

    func updateNSView(_ view: DrawerCapsuleScrollView, context: Context) {
        view.onEvent = onEvent
        view.enabled = enabled
    }

    static func dismantleNSView(_ view: DrawerCapsuleScrollView, coordinator: ()) { view.finishTracking() }
}

final class DrawerCapsuleScrollView: NSView {
    var onEvent: (DrawerCapsuleScrollEvent) -> Void = { _ in }
    var enabled = true {
        didSet { if oldValue && !enabled { finishTracking() } }
    }
    private var isTracking = false
    private var lastStepTime: TimeInterval = 0
    private var watchdog: Timer?

    /// Fast wheel spins turn several pages, but never faster than one page per interval.
    private static let stepInterval: TimeInterval = 0.12
    /// A gesture whose end never arrives (the pointer left the capsule mid-swipe) still settles.
    /// Resting fingers send no events either, so the watchdog only ends a gesture once the
    /// pointer is off the capsule.
    private static let trackingTimeout: TimeInterval = 0.3

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard enabled, super.hitTest(point) != nil,
              let event = NSApp.currentEvent, event.type == .scrollWheel else { return nil }
        // End events carry zero deltas and still belong to this gesture.
        return abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) ? self : nil
    }

    override func scrollWheel(with event: NSEvent) {
        guard enabled else { return }
        // Paging settles on its own spring; the system's momentum tail would turn a second page.
        guard event.momentumPhase.isEmpty else { return }
        if event.phase.isEmpty {
            let delta = event.scrollingDeltaY
            guard delta != 0, event.timestamp - lastStepTime >= Self.stepInterval else { return }
            lastStepTime = event.timestamp
            onEvent(.step(delta > 0 ? -1 : 1))
            return
        }
        if event.phase.contains(.began) { isTracking = true }
        guard isTracking else { return }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            finishTracking()
            return
        }
        if event.scrollingDeltaY != 0 { onEvent(.drag(event.scrollingDeltaY)) }
        armWatchdog()
    }

    private func armWatchdog() {
        watchdog?.invalidate()
        let timer = Timer(timeInterval: Self.trackingTimeout, repeats: false) { [weak self] _ in
            guard let self else { return }
            if self.isPointerInside { self.armWatchdog() } else { self.finishTracking() }
        }
        watchdog = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private var isPointerInside: Bool {
        guard let window else { return false }
        let inWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        return bounds.contains(convert(inWindow, from: nil))
    }

    func finishTracking() {
        watchdog?.invalidate()
        watchdog = nil
        guard isTracking else { return }
        isTracking = false
        onEvent(.dragEnded)
    }

    deinit { watchdog?.invalidate() }
}

// MARK: - Capsule App Icon

/// One directly clickable app in the capsule. Owns only the launch bounce; hover and press
/// are applied by the capsule, which owns the hit cells.
private struct DrawerCapsuleAppIcon: View {
    @ObservedObject private var iconRevision = AppIconRevision.shared
    let bundleID: String
    let size: CGFloat
    let bounceHeight: CGFloat
    /// Runtime-owned launch session state, rendered only (same contract as `LauncherChip`).
    let isLaunching: Bool

    @State private var bounceUp = false
    @State private var bounceTimer: Timer?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isPanelHeightResizing) private var isPanelHeightResizing

    var body: some View {
        Image(nsImage: AppIconResolver.icon(for: bundleID, points: size, displayScale: displayScale,
                                             colorScheme: colorScheme, allowsRendering: !isPanelHeightResizing))
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size / 4, style: .continuous))
            .offset(y: bounceUp ? -bounceHeight : 0)
            .animation(.easeInOut(duration: 0.25), value: bounceUp)
            .onAppear { if isLaunching { startBounce() } }
            .onDisappear { stopBounce() }
            .onChange(of: isLaunching) { launching in
                if launching { startBounce() } else { stopBounce() }
            }
    }

    /// Finite legs scheduled by a common-mode timer, as in `LauncherChip`: a hover or layout
    /// transaction cannot turn the bounce into one that outlives the launch.
    private func startBounce() {
        guard bounceTimer == nil else { return }
        bounceUp = true
        let timer = Timer(timeInterval: 0.25, repeats: true) { _ in bounceUp.toggle() }
        timer.tolerance = 0.02
        bounceTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopBounce() {
        bounceTimer?.invalidate()
        bounceTimer = nil
        bounceUp = false
    }
}
