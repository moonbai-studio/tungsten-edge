import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate, NSOpenSavePanelDelegate {
    private enum IconPicker {
        case choosing(NSOpenPanel, MenuBarIconTiming)
        case preparing(Task<Void, Never>)
        case ready(() -> Void)
    }

    private enum PresentationPhase: Equatable {
        case visible
        case minimizing
        case minimized
        case restoring
    }

    private let store: AppSettingsStore
    private let menuBarIconStore: MenuBarIconStore
    private let coordinator: SettingsCoordinator
    private let licenseStore: LicenseStore
    /// 「通用」页那颗「重新打开新手引导」按钮。闭包注入：引导窗归 `AppDelegate` 开
    /// （必须直通 `showWelcomeWindow()`，见那边的注释）。
    private let onShowWelcomeGuide: () -> Void
    private let displayTableProvider: @MainActor () -> WindowDisplayAttribution.Table
    private let displayTablePublisher: AnyPublisher<WindowDisplayAttribution.Table, Never>
    var onPresenceChange: ((SelfSettingsWindow.State?) -> Void)?
    var minimizeTargetProvider: (@MainActor (CGRect, String?) -> SelfSettingsWindow.MinimizeDestination)?
    var pinTransitionOverlayWindows: (([Int]) -> Void)? {
        didSet { minimizeAnimator.pinOverlayWindows = pinTransitionOverlayWindows }
    }
    private var window: SettingsWindow?
    private var hostingView: NSHostingView<SettingsWindowView>?
    private var iconPicker: IconPicker?
    private var feedbackAttachmentPanel: NSOpenPanel?
    private var feedbackAttachmentGeneration: UInt64 = 0
    private var removeIconConfirmationGeneration: UInt64 = 0
    private var sessionSubscriptions: Set<AnyCancellable> = []
    private var closedFrame: NSRect?
    private var hasPresented = false
    private var presentationPhase: PresentationPhase = .visible
    private var restoreShouldActivate = true
    private let minimizeAnimator = SettingsWindowMinimizeAnimator()
    private var cachedMinimizeSnapshot: SettingsWindowMinimizeAnimator.WindowSnapshot?
    private var minimizeGeneration: UInt64 = 0
    private var lastPublishedState: SelfSettingsWindow.State?
    private var lastVisibleDisplayUUID: String?
    private var pendingDisplayUUID: String?
    private var deferredKeyRecalcScheduled = false
    private var deferredTopologyEmitScheduled = false
    private var isTearingDown = false
    /// 所选标签（2026-08-24 分页）。controller 持有唯一一份 = 会话内记忆；
    /// 量高探针必须共享它，否则量的是别的页。有意不跨重启持久化。
    private let tabState = SettingsTabState()
    /// Feedback drafts outlive the window for the same reason: closing drops the host, and with
    /// it every `@State`. Deliberately not persisted across launches.
    private let feedbackDraft = FeedbackDraftState()
    private var diagnosticsSession: DiagnosticsSession?
    private let collectDiagnostics: (Bool, @escaping (String) -> Void) -> Void

    init(
        store: AppSettingsStore,
        menuBarIconStore: MenuBarIconStore,
        coordinator: SettingsCoordinator,
        licenseStore: LicenseStore,
        displayTableProvider: @escaping @MainActor () -> WindowDisplayAttribution.Table = {
            DisplayIdentity.attributionTable()
        },
        displayTablePublisher: AnyPublisher<WindowDisplayAttribution.Table, Never>,
        collectDiagnostics: @escaping (Bool, @escaping (String) -> Void) -> Void,
        onShowWelcomeGuide: @escaping () -> Void
    ) {
        self.store = store
        self.menuBarIconStore = menuBarIconStore
        self.coordinator = coordinator
        self.licenseStore = licenseStore
        self.displayTableProvider = displayTableProvider
        self.displayTablePublisher = displayTablePublisher
        self.collectDiagnostics = collectDiagnostics
        self.onShowWelcomeGuide = onShowWelcomeGuide
    }

    func present() {
        let window = window ?? makeWindow()
        if hostingView != nil {
            activateExistingWindow()
            return
        }
        minimizeAnimator.cancel()
        cachedMinimizeSnapshot = nil
        presentationPhase = .visible
        restoreShouldActivate = true
        window.animationBehavior = .default
        pendingDisplayUUID = nil
        deferredKeyRecalcScheduled = false
        deferredTopologyEmitScheduled = false
        isTearingDown = false
        let diagnostics = diagnosticsSession ?? DiagnosticsSession()
        diagnosticsSession = diagnostics
        if feedbackDraft.includesDiagnostics, diagnostics.report == nil, !diagnostics.collectionFailed {
            diagnostics.collect(using: collectDiagnostics)
        }
        if let closedFrame {
            window.setFrame(closedFrame, display: false)
            self.closedFrame = nil
        }
        let host = NSHostingView(
            rootView: SettingsWindowView(
                store: store,
                menuBarIconStore: menuBarIconStore,
                coordinator: coordinator,
                licenseStore: licenseStore,
                tabState: tabState,
                feedbackDraft: feedbackDraft,
                diagnostics: diagnostics,
                collectDiagnostics: collectDiagnostics,
                onShowWelcomeGuide: onShowWelcomeGuide,
                iconActions: MenuBarIconSettingsActions(
                    choose: { [weak self] completion in self?.chooseMenuBarIcon(completion: completion) },
                    remove: { [weak self] onFailure in self?.confirmRemoveMenuBarIcon(onFailure: onFailure) }
                ),
                chooseFeedbackAttachments: { [weak self] completion in
                    self?.chooseFeedbackAttachments(completion: completion)
                }
            )
        )
        window.contentView = host
        hostingView = host
        // 重开时把标题与工具栏选中态对齐会话记忆（便宜的保险，防将来有闭窗改选中的路径）。
        window.title = tabState.selected.title
        window.toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(tabState.selected.rawValue)

        sessionSubscriptions.removeAll()
        // 登录项在「通用」页首行：`.requiresApproval` 时下方动态显示「打开登录项设置…」入口，需要重测高度。
        // 另外两条在「授权」页：激活成功后少掉输入框那一行，留完邮箱后订阅块塌成一行。
        // 少了订阅，内容原地变矮不会重新量高度，只会在窗口里留一片空白。
        licenseStore.$state
            .dropFirst()
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.resizeToFitKeepingTopEdge() }
            }
            .store(in: &sessionSubscriptions)
        // 订阅块 2026-09-01 从「关于」搬到「授权」页。留完邮箱后整块塌成一行，
        // 这一页原地变矮——不补这条 sink 就只会在窗口里留一片空白。
        store.$hasSubscribed
            .dropFirst()
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.resizeToFitKeepingTopEdge() }
            }
            .store(in: &sessionSubscriptions)

        coordinator.$launchAtLoginState
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, self.tabState.selected == .general else { return }
                    self.resizeToFitKeepingTopEdge(animated: true)
                }
            }
            .store(in: &sessionSubscriptions)

        feedbackDraft.$includesDiagnostics
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    guard self?.tabState.selected == .feedback else { return }
                    self?.resizeToFitKeepingTopEdge()
                }
            }
            .store(in: &sessionSubscriptions)

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self else { return }
                self.scheduleIconDelivery()
                self.emitPresenceIfChanged()
                Task { @MainActor [coordinator = self.coordinator] in
                    _ = await coordinator.refreshLaunchAtLoginState()
                }
            }
            .store(in: &sessionSubscriptions)

        NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in
                guard let self else { return }
                if self.presentationPhase == .restoring {
                    self.restoreShouldActivate = false
                }
                self.emitPresenceIfChanged()
            }
            .store(in: &sessionSubscriptions)

        NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
            .sink { [weak self] _ in
                self?.emitPresenceIfChanged()
            }
            .store(in: &sessionSubscriptions)

        NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)
            .sink { [weak self] _ in
                self?.handleKeyWindowDidResign()
            }
            .store(in: &sessionSubscriptions)

        NotificationCenter.default.publisher(for: NSWindow.willBeginSheetNotification, object: window)
            .sink { [weak self] _ in
                self?.emitPresenceIfChanged()
            }
            .store(in: &sessionSubscriptions)

        NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification, object: window)
            .sink { [weak self] _ in
                self?.emitPresenceIfChanged()
            }
            .store(in: &sessionSubscriptions)

        displayTablePublisher
            .sink { [weak self] updatedTable in
                self?.handleDisplayTopologyChanged(updatedTable)
            }
            .store(in: &sessionSubscriptions)

        store.$windowLabelMode
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, self.tabState.selected == .general else { return }
                    self.resizeToFitKeepingTopEdge(animated: true)
                }
            }
            .store(in: &sessionSubscriptions)

        resizeToFitKeepingTopEdge()
        repairPlacement(isFirstPresentation: !hasPresented)
        hasPresented = true
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        emitPresenceIfChanged()
        Task { @MainActor [coordinator] in
            _ = await coordinator.refreshLaunchAtLoginState()
        }
    }

    func canMinimize() -> Bool {
        guard hostingView != nil, window != nil else { return false }
        return !isEffectivelyMinimized && !hasBlockingModal
    }

    func activateFromTaskbar() {
        guard hostingView != nil else { return }
        activateExistingWindow()
    }

    func minimizeFromTaskbar() {
        minimizeWindow()
    }

    func closeFromTaskbar() {
        close()
    }

    /// Tears down any in-flight transition overlay without altering session ownership (used on app
    /// termination).
    func cancelTransitionOverlay() {
        minimizeGeneration &+= 1
        minimizeAnimator.cancel()
        cachedMinimizeSnapshot = nil
    }

    func moveToDisplay(_ targetDisplayUUID: String) {
        guard hostingView != nil, let window else { return }
        let table = displayTableProvider()
        guard table.displays.contains(where: { $0.uuid == targetDisplayUUID }) else { return }
        if isEffectivelyMinimized {
            pendingDisplayUUID = targetDisplayUUID
            emitPresenceIfChanged()
            return
        }
        let wasRestoring = presentationPhase == .restoring
        if wasRestoring {
            minimizeGeneration &+= 1
            minimizeAnimator.cancel()
            cachedMinimizeSnapshot = nil
            presentationPhase = .visible
            window.animationBehavior = .none
        }
        pendingDisplayUUID = nil
        _ = performFrameMove(of: window, toDisplayUUID: targetDisplayUUID, table: table)
        switch SelfSettingsWindow.displayMovePresentation(
            wasRestoring: wasRestoring,
            restoreShouldActivate: restoreShouldActivate,
            isWindowVisible: window.isVisible
        ) {
        case .noChange:
            break
        case .orderFrontOnly:
            window.orderFront(nil)
            if wasRestoring { window.displayIfNeeded() }
        case .activateAndFocus:
            presentExistingWindowAndModal(window)
            window.displayIfNeeded()
        }
        if wasRestoring {
            window.animationBehavior = .default
        }
        emitPresenceIfChanged()
    }

    /// 外部收尾入口（权限丢失挂起）与任务条关闭共用路径。
    func close() {
        minimizeGeneration &+= 1
        removeIconConfirmationGeneration &+= 1
        minimizeAnimator.cancel()
        cachedMinimizeSnapshot = nil
        presentationPhase = .visible
        restoreShouldActivate = true
        isTearingDown = true
        cancelIconPicker()
        cancelFeedbackAttachmentPicker()
        if let window {
            window.animationBehavior = .default
            SelfSettingsWindow.dismissAttachedSheets(on: window)
        }
        window?.close()
        isTearingDown = false
        if hostingView != nil {
            tearDownSession()
        } else {
            emitPresenceIfChanged()
        }
    }

    func windowDidChangeScreen(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window, hostingView != nil else { return }
        emitPresenceIfChanged()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        tearDownSession()
    }

    private func tearDownSession() {
        guard hostingView != nil || lastPublishedState != nil else { return }
        let nestedTearDown = isTearingDown
        isTearingDown = true
        minimizeGeneration &+= 1
        removeIconConfirmationGeneration &+= 1
        minimizeAnimator.cancel()
        cachedMinimizeSnapshot = nil
        presentationPhase = .visible
        restoreShouldActivate = true
        window?.animationBehavior = .default
        pendingDisplayUUID = nil
        deferredKeyRecalcScheduled = false
        deferredTopologyEmitScheduled = false
        cancelIconPicker()
        cancelFeedbackAttachmentPicker()
        if let window {
            SelfSettingsWindow.dismissAttachedSheets(on: window)
        }
        coordinator.endLayoutEditing()
        if let window {
            closedFrame = window.frame
            window.contentView = NSView()
        }
        diagnosticsSession?.close()
        diagnosticsSession = nil
        sessionSubscriptions.removeAll()
        hostingView = nil
        lastVisibleDisplayUUID = nil
        isTearingDown = nestedTearDown
        if !nestedTearDown {
            emitPresenceIfChanged()
        }
        // tabState 与 feedbackDraft 有意不重置：重开回到同一标签，写了一半的反馈还在。
    }

    private var activeIconOpenPanel: NSOpenPanel? {
        if case let .choosing(panel, _) = iconPicker { return panel }
        return nil
    }

    private var isIconPickerChoosing: Bool { activeIconOpenPanel != nil }
    private var isFeedbackPickerOpen: Bool { feedbackAttachmentPanel != nil }

    private var hasBlockingModal: Bool {
        guard let window else { return false }
        return window.attachedSheet != nil || isIconPickerChoosing || isFeedbackPickerOpen
    }

    private var isEffectivelyMinimized: Bool {
        presentationPhase == .minimizing || presentationPhase == .minimized
    }

    private func minimizeWindow() {
        guard hostingView != nil, let window, canMinimize() else { return }
        coordinator.endLayoutEditing()
        if window.firstResponder is HotKeyRecorderNSView {
            window.makeFirstResponder(nil)
        }

        let interruptingRestore = presentationPhase == .restoring
        let interruptedPose = interruptingRestore ? minimizeAnimator.currentPose() : nil
        let snapshot: SettingsWindowMinimizeAnimator.WindowSnapshot?
        if interruptingRestore, let existing = cachedMinimizeSnapshot {
            snapshot = existing
        } else {
            snapshot = minimizeAnimator.captureSnapshot(of: window)
            cachedMinimizeSnapshot = snapshot
        }

        minimizeGeneration &+= 1
        let expectedGeneration = minimizeGeneration
        let table = displayTableProvider()
        let windowDisplayUUID = currentWindowDisplayUUID(for: window, table: table) ?? lastVisibleDisplayUUID
        if let windowDisplayUUID {
            lastVisibleDisplayUUID = windowDisplayUUID
        }
        let windowFrame = window.frame
        let destination = resolvedMinimizeDestination(
            windowFrame: windowFrame,
            windowDisplayUUID: windowDisplayUUID
        )

        guard let snapshot else {
            minimizeAnimator.cancel()
            presentationPhase = .minimized
            window.animationBehavior = .none
            window.orderOut(nil)
            handOffFocusIfNoOtherNormalWindowVisible(excluding: window)
            emitPresenceIfChanged()
            return
        }

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let flight = SelfSettingsWindow.MinimizeFlight.forMinimize(
            windowFrame: windowFrame,
            destination: destination,
            interruptedPose: interruptedPose,
            reduceMotion: reduceMotion
        )
        let hideRealWindowNow = presentationPhase == .visible
        presentationPhase = .minimizing
        emitPresenceIfChanged()

        if !hideRealWindowNow {
            handOffFocusIfNoOtherNormalWindowVisible(excluding: window)
        }

        minimizeAnimator.start(
            snapshot: snapshot,
            flight: flight,
            onOverlayReady: hideRealWindowNow ? { [weak self, weak window] in
                guard let self, let window,
                      self.minimizeGeneration == expectedGeneration else { return }
                window.animationBehavior = .none
                window.orderOut(nil)
                self.handOffFocusIfNoOtherNormalWindowVisible(excluding: window)
            } : nil,
            onComplete: { [weak self] in
                guard let self,
                      self.minimizeGeneration == expectedGeneration,
                      self.hostingView != nil,
                      self.presentationPhase == .minimizing else { return }
                self.presentationPhase = .minimized
                self.minimizeAnimator.dismissOverlay(afterOneFrame: false)
                self.emitPresenceIfChanged()
            }
        )
    }

    private func activateExistingWindow() {
        guard hostingView != nil, let window else { return }
        switch presentationPhase {
        case .minimizing, .minimized:
            restoreMinimizedWindowAndPresent()
        case .restoring:
            restoreShouldActivate = true
            NSApp.activate(ignoringOtherApps: true)
            emitPresenceIfChanged()
        case .visible:
            presentExistingWindowAndModal(window)
            emitPresenceIfChanged()
        }
    }

    private func restoreMinimizedWindowAndPresent() {
        guard hostingView != nil, let window else { return }
        let interruptedPose = presentationPhase == .minimizing ? minimizeAnimator.currentPose() : nil

        applyPendingDisplayMoveIfNeeded(on: window)
        repairPlacement(isFirstPresentation: false)

        let table = displayTableProvider()
        let windowDisplayUUID = currentWindowDisplayUUID(for: window, table: table) ?? lastVisibleDisplayUUID
        if let windowDisplayUUID {
            lastVisibleDisplayUUID = windowDisplayUUID
        }
        let windowFrame = window.frame

        let snapshot: SettingsWindowMinimizeAnimator.WindowSnapshot?
        if let existing = cachedMinimizeSnapshot, existing.size == windowFrame.size {
            snapshot = existing
        } else {
            snapshot = minimizeAnimator.captureSnapshot(of: window) ?? cachedMinimizeSnapshot
            cachedMinimizeSnapshot = snapshot
        }

        minimizeGeneration &+= 1
        let expectedGeneration = minimizeGeneration
        restoreShouldActivate = true

        guard let snapshot else {
            minimizeAnimator.cancel()
            presentationPhase = .visible
            window.animationBehavior = .none
            presentExistingWindowAndModal(window)
            window.animationBehavior = .default
            emitPresenceIfChanged()
            return
        }

        let origin = resolvedMinimizeDestination(
            windowFrame: windowFrame,
            windowDisplayUUID: windowDisplayUUID
        )
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let flight = SelfSettingsWindow.MinimizeFlight.forRestore(
            windowFrame: windowFrame,
            origin: origin,
            interruptedPose: interruptedPose,
            reduceMotion: reduceMotion
        )

        presentationPhase = .restoring
        NSApp.activate(ignoringOtherApps: true)
        emitPresenceIfChanged()

        minimizeAnimator.start(
            snapshot: snapshot,
            flight: flight,
            onOverlayReady: nil,
            onComplete: { [weak self, weak window] in
                guard let self, let window,
                      self.minimizeGeneration == expectedGeneration,
                      self.hostingView != nil,
                      self.presentationPhase == .restoring else { return }
                self.presentationPhase = .visible
                // Suppress AppKit's default open pop-in animation so the real window takes over
                // seamlessly beneath the stationary 1.0-scale overlay.
                window.animationBehavior = .none
                if self.restoreShouldActivate {
                    self.presentExistingWindowAndModal(window)
                } else {
                    window.orderFront(nil)
                }
                window.displayIfNeeded()
                self.minimizeAnimator.dismissOverlay(afterOneFrame: true) { [weak window] in
                    window?.animationBehavior = .default
                }
                self.cachedMinimizeSnapshot = nil
                self.emitPresenceIfChanged()
            }
        )
    }

    private func resolvedMinimizeDestination(
        windowFrame: CGRect,
        windowDisplayUUID: String?
    ) -> SelfSettingsWindow.MinimizeDestination {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return .fadeInPlace }
        return minimizeTargetProvider?(windowFrame, windowDisplayUUID) ?? .fadeInPlace
    }

    /// Because self-managed minimize uses `orderOut(nil)` instead of `NSWindow.miniaturize(nil)`,
    /// an accessory app stays active with zero visible normal windows unless we yield focus back.
    private func handOffFocusIfNoOtherNormalWindowVisible(excluding settingsWindow: NSWindow) {
        guard NSApp.isActive else { return }
        let hasOtherNormalWindow = NSApp.windows.contains { candidate in
            candidate !== settingsWindow
                && candidate.isVisible
                && candidate.level == .normal
                && candidate.canBecomeKey
        }
        if !hasOtherNormalWindow {
            NSApp.deactivate()
        }
    }

    private func presentExistingWindowAndModal(_ window: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        if let sheet = window.attachedSheet {
            window.orderFront(nil)
            sheet.makeKeyAndOrderFront(nil)
        } else if let panel = activeIconOpenPanel {
            window.orderFront(nil)
            panel.makeKeyAndOrderFront(nil)
        } else {
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func handleKeyWindowDidResign() {
        guard hostingView != nil else { return }
        if NSApp.isActive, NSApp.keyWindow == nil {
            guard !deferredKeyRecalcScheduled else { return }
            deferredKeyRecalcScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.deferredKeyRecalcScheduled = false
                self.emitPresenceIfChanged()
            }
            return
        }
        emitPresenceIfChanged()
    }

    private func handleDisplayTopologyChanged(_ updatedTable: WindowDisplayAttribution.Table) {
        guard hostingView != nil else { return }
        // Settle any mid-flight overlay immediately when screen geometry changes so an overlay panel
        // never lingers against stale display frames.
        if presentationPhase == .minimizing {
            minimizeGeneration &+= 1
            minimizeAnimator.cancel()
            presentationPhase = .minimized
            window?.animationBehavior = .none
            window?.orderOut(nil)
        } else if presentationPhase == .restoring, let window {
            minimizeGeneration &+= 1
            minimizeAnimator.cancel()
            cachedMinimizeSnapshot = nil
            presentationPhase = .visible
            repairPlacement(isFirstPresentation: false)
            window.animationBehavior = .none
            if restoreShouldActivate {
                presentExistingWindowAndModal(window)
            } else {
                window.orderFront(nil)
            }
            window.animationBehavior = .default
        }
        // Observe the updated topology table rather than racing `didChangeScreenParametersNotification`
        // against `TaskbarScreenOrchestrator`. Prune synchronously from `updatedTable` (so a back-to-back
        // unplug -> replug cannot miss the removal) and emit on the next main-queue turn after
        // `DisplayTopologyStore` commits `@Published var table` and its routing properties.
        pendingDisplayUUID = SelfSettingsWindow.reconciledPendingDisplayUUID(
            pendingDisplayUUID,
            in: updatedTable
        )
        guard !deferredTopologyEmitScheduled else { return }
        deferredTopologyEmitScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.deferredTopologyEmitScheduled = false
            self.emitPresenceIfChanged()
        }
    }

    private func currentPresenceState() -> SelfSettingsWindow.State? {
        guard hostingView != nil, let window else { return nil }
        let minimized = isEffectivelyMinimized
        let status: SelfSettingsWindow.Status
        if minimized {
            status = .minimized
        } else if presentationPhase == .restoring {
            status = restoreShouldActivate ? .active : .inactive
        } else {
            let key = NSApp.keyWindow
            let isActive = NSApp.isActive
                && (key === window
                    || key?.sheetParent === window
                    || (isIconPickerChoosing && key === activeIconOpenPanel))
            status = isActive ? .active : .inactive
        }
        let canMinimize = !minimized && !hasBlockingModal

        let table = displayTableProvider()
        let displayUUID: String?
        if let pending = pendingDisplayUUID,
           table.displays.contains(where: { $0.uuid == pending }) {
            // Keep publishing the valid pending destination throughout restore until the
            // frame move verifies or fails, so the chip never jumps back to the old screen first.
            displayUUID = pending
        } else {
            if !minimized, let live = currentWindowDisplayUUID(for: window, table: table) {
                lastVisibleDisplayUUID = live
            }
            displayUUID = lastVisibleDisplayUUID
        }
        return SelfSettingsWindow.State(
            status: status,
            displayUUID: displayUUID,
            canMinimize: canMinimize
        )
    }

    private func emitPresenceIfChanged() {
        guard !isTearingDown else { return }
        if hostingView != nil, let window {
            window.standardWindowButton(.miniaturizeButton)?.isEnabled = !hasBlockingModal
        }
        let next = currentPresenceState()
        guard next != lastPublishedState else { return }
        lastPublishedState = next
        onPresenceChange?(next)
    }

    private func currentWindowDisplayUUID(
        for window: NSWindow,
        table: WindowDisplayAttribution.Table
    ) -> String? {
        let primaryScreenHeight = NSScreen.screens.first?.frame.maxY ?? NSScreen.main?.frame.maxY ?? 0
        let quartzFrame = WindowLiftAvoidance.quartzFrame(
            fromAppKit: window.frame,
            primaryScreenHeight: primaryScreenHeight
        )
        if let attributed = WindowDisplayAttribution.displayUUID(for: quartzFrame, table: table) {
            return attributed
        }
        return window.screen.flatMap { DisplayIdentity.uuidString(for: $0) }
    }

    private func applyPendingDisplayMoveIfNeeded(on window: NSWindow) {
        guard let targetUUID = pendingDisplayUUID else { return }
        let table = displayTableProvider()
        if table.displays.contains(where: { $0.uuid == targetUUID }) {
            let landed = performFrameMove(of: window, toDisplayUUID: targetUUID, table: table)
            pendingDisplayUUID = nil
            if !landed, let actual = currentWindowDisplayUUID(for: window, table: table) {
                lastVisibleDisplayUUID = actual
            }
        } else {
            pendingDisplayUUID = nil
            if let actual = currentWindowDisplayUUID(for: window, table: table) {
                lastVisibleDisplayUUID = actual
            }
        }
    }

    @discardableResult
    private func performFrameMove(
        of window: NSWindow,
        toDisplayUUID targetDisplayUUID: String,
        table: WindowDisplayAttribution.Table
    ) -> Bool {
        guard let targetScreen = NSScreen.screens.first(where: {
            DisplayIdentity.uuidString(for: $0) == targetDisplayUUID
        }) else {
            return false
        }
        let primaryScreenHeight = NSScreen.screens.first?.frame.maxY ?? NSScreen.main?.frame.maxY ?? 0
        let originalFrame = window.frame
        let sourceDisplayUUID = currentWindowDisplayUUID(for: window, table: table) ?? lastVisibleDisplayUUID
        let titlebarHeight = max(1, window.frame.height - window.contentLayoutRect.height)
        guard let targetFrame = SelfSettingsWindow.movedAppKitFrame(
            windowAppKitFrame: originalFrame,
            sourceDisplayUUID: sourceDisplayUUID,
            targetDisplayUUID: targetDisplayUUID,
            targetVisibleAppKitFrame: targetScreen.visibleFrame,
            titlebarHeight: titlebarHeight,
            table: table,
            primaryScreenHeight: primaryScreenHeight
        ) else {
            return false
        }
        let wasVisible = window.isVisible
        window.setFrame(targetFrame, display: wasVisible)
        let actualQuartz = WindowLiftAvoidance.quartzFrame(
            fromAppKit: window.frame,
            primaryScreenHeight: primaryScreenHeight
        )
        if WindowDisplayMove.landedOnTarget(actual: actualQuartz, target: targetDisplayUUID, table: table) {
            lastVisibleDisplayUUID = targetDisplayUUID
            return true
        }
        window.setFrame(originalFrame, display: wasVisible)
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if case let .choosing(panel, timing) = iconPicker, notification.object as? NSWindow === panel {
            timing.mark("chooser key")
        } else if notification.object as? NSWindow === window {
            scheduleIconDelivery()
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard case let .choosing(panel, timing) = iconPicker,
              notification.object as? NSWindow === panel,
              panel.occlusionState.contains(.visible) else { return }
        timing.mark("chooser AppKit visible")
    }

    private var iconHost: NSWindow? {
        guard hostingView != nil, let window, presentationPhase == .visible, window.isVisible,
              tabState.selected == .advanced,
              window.attachedSheet == nil else { return nil }
        return window
    }

    private func chooseMenuBarIcon(completion: @escaping (Result<MenuBarIconStore.ImportPreview, Error>) -> Void) {
        guard let host = iconHost, NSApp.isActive, !menuBarIconStore.isBusy else { return }
        if case let .choosing(panel, _) = iconPicker {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        guard iconPicker == nil, host.isKeyWindow else { return }
        let timing = MenuBarIconTiming()
        timing.mark("choose action")
        let panel = NSOpenPanel()
        timing.mark("chooser constructed")
        panel.delegate = self
        panel.allowedContentTypes = [.svg, .png]
        panel.resolvesAliases = false
        panel.message = String(localized: "Choose a PNG or a static SVG. A plain background works best.")
        iconPicker = .choosing(panel, timing)
        emitPresenceIfChanged()
        timing.mark("chooser begin")
        panel.begin { [weak self, weak panel] response in
            guard let panel else { return }
            self?.completeIconChoice(panel, response: response, completion: completion)
        }
        timing.mark("chooser begin returned")
    }

    private func completeIconChoice(_ panel: NSOpenPanel, response: NSApplication.ModalResponse,
                                    completion: @escaping (Result<MenuBarIconStore.ImportPreview, Error>) -> Void) {
        guard case let .choosing(current, _) = iconPicker, current === panel else { return }
        iconPicker = nil
        emitPresenceIfChanged()
        guard let host = iconHost else { return }
        let url = response == .OK ? panel.url : nil
        let timing = MenuBarIconTiming()
        if NSApp.isActive, !NSApp.windows.contains(where: { $0 !== host && $0 !== panel && $0.isKeyWindow }) {
            host.makeKeyAndOrderFront(nil)
        }
        guard let url else { return }
        timing.mark("file accepted")
        let task = Task { @MainActor [weak self, menuBarIconStore] in
            let result: Result<MenuBarIconStore.ImportPreview, Error>
            do {
                result = .success(try await menuBarIconStore.prepareImport(from: url, timing: timing))
            } catch is CancellationError {
                if !Task.isCancelled { self?.iconPicker = nil }
                return
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled, let self else { return }
            self.iconPicker = .ready { completion(result) }
            self.deliverIconChoice()
        }
        iconPicker = .preparing(task)
    }

    private func scheduleIconDelivery() {
        guard case .ready = iconPicker else { return }
        DispatchQueue.main.async { [weak self] in self?.deliverIconChoice() }
    }

    private func deliverIconChoice() {
        guard case let .ready(deliver) = iconPicker, NSApp.isActive, iconHost?.isKeyWindow == true else { return }
        iconPicker = nil
        deliver()
    }

    private func cancelIconPicker() {
        let current = iconPicker
        iconPicker = nil
        switch current {
        case let .choosing(panel, _): panel.cancel(nil)
        case let .preparing(task): task.cancel()
        case .ready, nil: break
        }
        emitPresenceIfChanged()
    }

    private func chooseFeedbackAttachments(completion: @escaping ([URL]) -> Void) {
        guard hostingView != nil, let host = window, host.isVisible,
              !isEffectivelyMinimized, host.attachedSheet == nil,
              feedbackAttachmentPanel == nil else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = SettingsWindowView.feedbackAttachmentContentTypes
        panel.prompt = String(localized: "Attach")
        panel.message = String(localized: "Choose screenshots or screen recordings to send with your feedback.")
        feedbackAttachmentGeneration &+= 1
        let generation = feedbackAttachmentGeneration
        feedbackAttachmentPanel = panel
        emitPresenceIfChanged()
        panel.beginSheetModal(for: host) { [weak self, weak panel] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.feedbackAttachmentPanel === panel {
                    self.feedbackAttachmentPanel = nil
                }
                self.emitPresenceIfChanged()
                guard self.feedbackAttachmentGeneration == generation,
                      self.hostingView != nil,
                      response == .OK,
                      let urls = panel?.urls else { return }
                completion(urls)
            }
        }
    }

    private func cancelFeedbackAttachmentPicker() {
        feedbackAttachmentGeneration &+= 1
        guard let panel = feedbackAttachmentPanel else { return }
        feedbackAttachmentPanel = nil
        panel.cancel(nil)
        emitPresenceIfChanged()
    }

    private func confirmRemoveMenuBarIcon(onFailure: @escaping () -> Void) {
        guard iconPicker == nil, !menuBarIconStore.isBusy,
              let host = iconHost, host.isKeyWindow, let hostingView else { return }
        removeIconConfirmationGeneration &+= 1
        let generation = removeIconConfirmationGeneration
        let alert = NSAlert()
        alert.messageText = String(localized: "Remove Custom Icon?")
        alert.informativeText = String(localized: "Only the copy saved by Tungsten Edge will be removed. Your original file will not be deleted.")
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: String(localized: "Remove Icon")).hasDestructiveAction = true
        alert.beginSheetModal(for: host) { [weak self, weak hostingView] response in
            MainActor.assumeIsolated {
                guard let self, let hostingView,
                      SelfSettingsWindow.shouldApplyRemoveIconConfirmation(
                          response: response,
                          capturedGeneration: generation,
                          currentGeneration: self.removeIconConfirmationGeneration,
                          hostMatches: self.hostingView === hostingView,
                          iconPickerIdle: self.iconPicker == nil
                      ) else { return }
                Task { @MainActor [weak self, weak hostingView] in
                    guard let self, let hostingView,
                          SelfSettingsWindow.shouldApplyRemoveIconConfirmation(
                              response: response,
                              capturedGeneration: generation,
                              currentGeneration: self.removeIconConfirmationGeneration,
                              hostMatches: self.hostingView === hostingView,
                              iconPickerIdle: self.iconPicker == nil
                          ) else { return }
                    do {
                        try await self.menuBarIconStore.removeCustomIcon()
                    } catch is CancellationError {
                        return
                    } catch {
                        if self.removeIconConfirmationGeneration == generation,
                           self.hostingView === hostingView {
                            onFailure()
                        }
                    }
                }
            }
        }
    }

    /// A window losing key keeps its first responder, so a recorder left recording would still
    /// be recording when the user clicks back and swallow the next ⌘W as the new hot key.
    func windowDidResignKey(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        coordinator.endLayoutEditing()
        guard window.firstResponder is HotKeyRecorderNSView else { return }
        window.makeFirstResponder(nil)
    }

    // MARK: 标签页

    /// 防 NSToolbar 自动校验把图标项置灰（我们的五个标签恒可点）。
    func validateToolbarItem(_ item: NSToolbarItem) -> Bool { true }

    @objc private func selectToolbarTab(_ sender: NSToolbarItem) {
        guard let tab = SettingsTab(rawValue: sender.itemIdentifier.rawValue) else { return }
        select(tab: tab)
    }

    private func select(tab: SettingsTab) {
        coordinator.endLayoutEditing()
        // 点已选中的标签早退，不空放一遍高度动画。
        guard tabState.selected != tab else { return }
        cancelIconPicker()
        // **先改再量**：量高探针共享这份 tabState，改完它量到的才是新页。
        tabState.selected = tab
        window?.toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(tab.rawValue)
        window?.title = tab.title
        resizeToFitKeepingTopEdge(animated: true)
    }

    private func makeWindow() -> SettingsWindow {
        let window = SettingsWindow(
            contentRect: NSRect(x: 0, y: 0, width: SettingsWindowView.contentWidth, height: 520),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.onRequestMinimize = { [weak self] in self?.minimizeWindow() }
        window.canPerformMinimize = { [weak self] in self?.canMinimize() ?? false }
        // 标题跟随所选标签（偏好设置惯例）；原静态标题的本地化 key 已随之删除。
        window.title = tabState.selected.title
        window.toolbarStyle = .preference
        let toolbar = NSToolbar(identifier: "SettingsToolbar")
        toolbar.delegate = self
        toolbar.allowsUserCustomization = false
        // 不落 NSToolbar Configuration 偏好键——与「不开 frame autosave」同族。
        toolbar.autosavesConfiguration = false
        toolbar.displayMode = .iconAndLabel
        window.toolbar = toolbar
        toolbar.selectedItemIdentifier = NSToolbarItem.Identifier(tabState.selected.rawValue)
        window.level = .normal
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.window = window
        return window
    }

    /// 切页与高级设置展开/收起走动画（顶边左边固定、底边动画到新高度）。
    /// `present()` 与授权 sink 走默认 false——与一页式时代的行为一致。
    private func resizeToFitKeepingTopEdge(animated: Bool = false) {
        guard let window, let diagnosticsSession else { return }
        // The probe must carry the same fixed width as the real window (`SettingsWindowView` puts
        // `.frame(width:)` outside its ScrollView). `fittingSize` proposes no width, so without it
        // every wrapping note measures single-line and the window comes up short by one line per
        // note that wraps — invisible in English, 30–45pt of clipped content in German and French.
        let probe = NSHostingView(
            rootView: SettingsWindowContent(
                store: store,
                menuBarIconStore: menuBarIconStore,
                coordinator: coordinator,
                licenseStore: licenseStore,
                tabState: tabState,
                feedbackDraft: feedbackDraft,
                diagnostics: diagnosticsSession,
                collectDiagnostics: collectDiagnostics,
                onShowWelcomeGuide: onShowWelcomeGuide,
                iconActions: nil,
                chooseFeedbackAttachments: nil
            )
            .frame(width: SettingsWindowView.contentWidth)
        )
        probe.setFrameSize(NSSize(width: SettingsWindowView.contentWidth, height: 0))
        probe.layoutSubtreeIfNeeded()
        let naturalHeight = probe.fittingSize.height
        let visibleHeight = preferredScreen()?.visibleFrame.height ?? 900
        // 下限 160：320 是一页式的地板，分页后最矮的「高级」页自然高不到它，硬撑会留一段空白。
        let contentHeight = max(160, min(naturalHeight, visibleHeight - 80))
        let oldTop = window.frame.maxY
        let effectiveAnimated = animated && presentationPhase == .visible
        if presentationPhase != .visible {
            cachedMinimizeSnapshot = nil
        }
        guard effectiveAnimated else {
            window.setContentSize(NSSize(width: SettingsWindowView.contentWidth, height: contentHeight))
            if hasPresented {
                window.setFrameOrigin(NSPoint(x: window.frame.minX, y: oldTop - window.frame.height))
                repairPlacement(isFirstPresentation: false)
            }
            return
        }
        // 切页动画：必须用**实例**的 frameRect(forContentRect:)——它含标题栏 + 工具栏高度，
        // 类方法不含，会让窗口每切一页长高一个工具栏。修位在动画**前**做：
        // 动画进行中读 window.frame 是插值，动画后再修会按半路的帧去钳。
        let contentRect = NSRect(x: 0, y: 0, width: SettingsWindowView.contentWidth, height: contentHeight)
        var target = window.frameRect(forContentRect: contentRect)
        target.origin.x = window.frame.minX
        target.origin.y = oldTop - target.height
        let titlebarHeight = max(1, window.frame.height - window.contentLayoutRect.height)
        let repaired = AccessoryWindowPresentation.repairedFrame(
            windowFrame: target,
            titlebarHeight: titlebarHeight,
            visibleFrames: NSScreen.screens.map(\.visibleFrame),
            preferredVisibleFrame: preferredScreen()?.visibleFrame,
            isFirstPresentation: false
        )
        window.setFrame(repaired ?? target, display: true, animate: true)
    }

    private func repairPlacement(isFirstPresentation: Bool) {
        guard let window else { return }
        let screens = NSScreen.screens
        let visibleFrames = screens.map(\.visibleFrame)
        let preferred = preferredScreen()?.visibleFrame
        let titlebarHeight = max(1, window.frame.height - window.contentLayoutRect.height)
        guard let repaired = AccessoryWindowPresentation.repairedFrame(
            windowFrame: window.frame,
            titlebarHeight: titlebarHeight,
            visibleFrames: visibleFrames,
            preferredVisibleFrame: preferred,
            isFirstPresentation: isFirstPresentation
        ) else { return }
        window.setFrame(repaired, display: false)
    }

    private func preferredScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) } ?? window?.screen ?? NSScreen.main
    }
}

extension SettingsWindowController: NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        SettingsTab.allCases.map { NSToolbarItem.Identifier($0.rawValue) }
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    /// 漏掉这一条，标签点了会响应但**永不高亮**——AppKit 只给 selectable 集里的项画选中态。
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let tab = SettingsTab(rawValue: itemIdentifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = tab.title
        item.paletteLabel = tab.title
        item.image = NSImage(systemSymbolName: tab.symbolName, accessibilityDescription: tab.title)
        item.target = self
        item.action = #selector(selectToolbarTab(_:))
        return item
    }
}
