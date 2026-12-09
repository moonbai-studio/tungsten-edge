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

    private let store: AppSettingsStore
    private let menuBarIconStore: MenuBarIconStore
    private let coordinator: SettingsCoordinator
    private let licenseStore: LicenseStore
    /// 「通用」页那颗「重新打开新手引导」按钮。闭包注入：引导窗归 `AppDelegate` 开
    /// （必须直通 `showWelcomeWindow()`，见那边的注释）。
    private let onShowWelcomeGuide: () -> Void
    private var window: NSWindow?
    private var hostingView: NSHostingView<SettingsWindowView>?
    private var iconPicker: IconPicker?
    private var sessionSubscriptions: Set<AnyCancellable> = []
    private var closedFrame: NSRect?
    private var hasPresented = false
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
        collectDiagnostics: @escaping (Bool, @escaping (String) -> Void) -> Void,
        onShowWelcomeGuide: @escaping () -> Void
    ) {
        self.store = store
        self.menuBarIconStore = menuBarIconStore
        self.coordinator = coordinator
        self.licenseStore = licenseStore
        self.collectDiagnostics = collectDiagnostics
        self.onShowWelcomeGuide = onShowWelcomeGuide
    }

    func present() {
        let window = window ?? makeWindow()
        if hostingView != nil, window.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        let diagnostics = diagnosticsSession ?? DiagnosticsSession()
        diagnosticsSession = diagnostics
        if feedbackDraft.includesDiagnostics, diagnostics.report == nil, !diagnostics.collectionFailed {
            diagnostics.collect(using: collectDiagnostics)
        }
        if tabState.selected == .diagnostics { diagnostics.loadIssues() }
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
                )
            )
        )
        window.contentView = host
        hostingView = host
        // 重开时把标题与工具栏选中态对齐会话记忆（便宜的保险，防将来有闭窗改选中的路径）。
        window.title = tabState.selected.title
        window.toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(tabState.selected.rawValue)

        sessionSubscriptions.removeAll()
        // 登录项 2026-08-24 起只在状态栏菜单，设置窗口没有会变高矮的登录行了，它那条量高订阅随之删除。
        // 剩下两条都在「授权」页：激活成功后少掉输入框那一行，留完邮箱后订阅块塌成一行。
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

        // Expanding the event log on the diagnostics pane grows it in place.
        diagnostics.$issuesExpanded
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.resizeToFitKeepingTopEdge() }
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

        tabState.$advancedSettingsExpanded
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] expanded in
                if !expanded { self?.cancelIconPicker() }
                DispatchQueue.main.async {
                    guard self?.tabState.selected == .advanced else { return }
                    self?.resizeToFitKeepingTopEdge(animated: true)
                }
            }
            .store(in: &sessionSubscriptions)

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.scheduleIconDelivery() }
            .store(in: &sessionSubscriptions)

        store.$fixedWindowLabelWidth
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, self.tabState.selected == .advanced,
                          self.tabState.advancedSettingsExpanded else { return }
                    self.resizeToFitKeepingTopEdge(animated: true)
                }
            }
            .store(in: &sessionSubscriptions)

        resizeToFitKeepingTopEdge()
        repairPlacement(isFirstPresentation: !hasPresented)
        hasPresented = true
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// 外部收尾入口（权限丢失挂起）。`close()` 会触发 `windowWillClose`，清理走那一条路。
    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        cancelIconPicker()
        coordinator.endLayoutEditing()
        closedFrame = window.frame
        diagnosticsSession?.close()
        diagnosticsSession = nil
        sessionSubscriptions.removeAll()
        tabState.advancedSettingsExpanded = false
        window.contentView = NSView()
        hostingView = nil
        // tabState 与 feedbackDraft 有意不重置：重开回到同一标签，写了一半的反馈还在。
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
        guard hostingView != nil, let window, window.isVisible,
              tabState.selected == .advanced, tabState.advancedSettingsExpanded,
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
    }

    private func confirmRemoveMenuBarIcon(onFailure: @escaping () -> Void) {
        guard iconPicker == nil, !menuBarIconStore.isBusy,
              let host = iconHost, host.isKeyWindow, let hostingView else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Remove Custom Icon?")
        alert.informativeText = String(localized: "Only the copy saved by Tungsten Edge will be removed. Your original file will not be deleted.")
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: String(localized: "Remove Icon")).hasDestructiveAction = true
        alert.beginSheetModal(for: host) { [weak self, weak hostingView] response in
            guard response == .alertSecondButtonReturn else { return }
            Task { @MainActor in
                guard let self, let hostingView, self.hostingView === hostingView,
                      self.iconPicker == nil else { return }
                do {
                    try await self.menuBarIconStore.removeCustomIcon()
                } catch is CancellationError {
                    return
                } catch {
                    if self.hostingView === hostingView { onFailure() }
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
        if tab == .diagnostics { diagnosticsSession?.loadIssues() }
        // **先改再量**：量高探针共享这份 tabState，改完它量到的才是新页。
        tabState.selected = tab
        window?.toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(tab.rawValue)
        window?.title = tab.title
        resizeToFitKeepingTopEdge(animated: true)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: SettingsWindowView.contentWidth, height: 520),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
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
                iconActions: nil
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
        guard animated else {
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
