import AppKit
import Combine
import SwiftUI

@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    enum QuitChoice: Sendable {
        case restore
        case quitWithoutRestoring(suppressPrompt: Bool)
        case cancel
    }

    typealias TerminationScheduler = (@escaping @MainActor () -> Void) -> Void

    private let store: AppSettingsStore
    private let menuBarIconStore: MenuBarIconStore
    private var menuBarIconSubscription: AnyCancellable?
    private var statusImage: NSImage?
    private var badgedStatusImage: NSImage?
    private let settingsCoordinator: SettingsCoordinator
    // 闭包注入而非直接依赖 PermissionService：测试 target 编译本文件但不含 PermissionService.swift。
    private let isAccessibilityTrusted: () -> Bool
    private let onShowDebugConsole: () -> Void
    private let onExportDebugSnapshot: () -> Void
    private let onShowSettings: () -> Void
    /// 菜单开 / 关。任务条的边缘自动隐藏要在菜单开着时停摆，否则空闲计时照跑，
    /// 任务条会从弹出的菜单底下缩掉（同 `folderPopupOpen`）。走闭包是因为
    /// `PanelCoordinator` 在权限引导完成前根本不存在。
    private let onMenuVisibilityChanged: (Bool) -> Void
    private let onQuit: TerminationScheduler
    private let promptQuit: @MainActor () async -> QuitChoice
    private let showError: @MainActor (String, String) async -> Void
    /// 当前显隐快捷键的展示字形。走闭包现取：用户改键后组标题要在下次打开时跟着变。
    private let hotKeyGlyphs: () -> String
    // 闭包注入：注册状态归 AppDelegate 持有的 GlobalHotKeyMonitor，菜单每次刷新时现查。
    private let isToggleHotKeyRegistered: () -> Bool
    /// 在场屏快照的来源。闭包注入而非直接调 `DisplayIdentity`：测试 target 编译本文件
    /// 但不含 `Platform/`（同 `isAccessibilityTrusted` 的理由）。
    private let connectedScreens: () -> [(uuid: String, title: String)]
    /// 屏幕快照缓存。**菜单路径只读它，绝不现算**——`localizedName` 会读 IODisplay，
    /// 菜单路径上的主线程系统 I/O 会让 macOS 合并 mouse-moved 事件（菜单划不动）。
    private var connectedScreensCache: [(uuid: String, title: String)] = []
    private var screenParametersObserver: NSObjectProtocol?
    private var edgeDelaySubscription: AnyCancellable?
    /// 待装新版的提示：图标上那个点要在菜单关着时也能亮起来，所以单独订阅。
    private var pendingUpdateSubscription: AnyCancellable?
    private var systemTruthRefreshTask: Task<Void, Never>?
    private var isMenuOpen = false
    private(set) var quitInFlight = false
    private var isPreparedForTaskbarPresentation = false
    /// 本次菜单是不是从任务条右键弹出来的。菜单锚在任务条上沿，任务条一缩它就悬空了，
    /// 所以这条路径下**不做实时预览**（owner 2026-08-03）；状态栏图标那条不受影响。
    private var isPresentedFromTaskbar = false

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let permissionWarningItem = NSMenuItem(title: String(localized: "Accessibility Permission Required"), action: #selector(openAccessibilitySettings), keyEquivalent: "")
    private let permissionWarningSeparator = NSMenuItem.separator()
    private let settingsItem = NSMenuItem(title: String(localized: "Settings…"), action: #selector(showSettings), keyEquivalent: ",")
    /// 登录项 2026-08-24 当天两度搬家：随菜单去重挪去设置窗口，owner 复议后**回到菜单做第一项**、
    /// 设置窗口不再放（仍不重复）。别再挪回设置窗口，除非 owner 再开口。
    private let launchAtLoginItem = NSMenuItem(title: String(localized: "Open at Login"), action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
    private let openLoginItemsSettingsItem = NSMenuItem(title: String(localized: "Open Login Items Settings…"), action: #selector(openLoginItemsSettings), keyEquivalent: "")
    /// The menu's one update row, always present: 「检查更新…」, or 「安装 vX.Y.Z…」 with a red dot
    /// while an update waits — the dot has to be seen even when nobody went looking. Both
    /// states run the same Sparkle check, and swapping text instead of adding a row keeps the
    /// menu's height fixed while it is on screen (a taskbar-anchored menu would drift).
    private let updateItem = NSMenuItem(title: String(localized: "Check for Updates…"), action: #selector(checkForUpdates), keyEquivalent: "")
    /// 钨极组的分组标题，恒不可点（title 在 refreshEdgeSectionTitle 里随热键注册状态落）。
    private let edgeSectionItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let edgeSectionHeader = MenuStaticSectionHeaderView(title: "")
    // 中转站 / 悬停显示应用名 / 最大化避让 / 任务条大小 2026-09-01 从设置窗口搬回菜单
    // （owner 拍板，反转 2026-08-03 的分工）：它们是调外观时随手要切的，为此开一次窗不值。
    // 四项并进钨极组（不另起帽子），与「单/多屏模式 ▸」同组。

    /// 分组标题，恒不可点（title 在 configureMenu 里落）。
    private let nativeDockSectionItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let nativeDockSectionHeader = MenuStaticSectionHeaderView(title: AutoHideToggleMenuModel.nativeDockSectionTitle)
    /// 滑块草稿的唯一提交入口，默认隐藏。承载的是**真按钮**而不是普通菜单文字行：
    /// 做成菜单行时它和邻居（「打开系统 Dock 设置…」）视觉权重一样，混在菜单里不显眼，
    /// 而用户刚拖完滑块视线还在滑块上，错过它就从「会闪但生效了」变成
    /// 「以为设好了其实没生效」——比原来的闪更糟（owner 2026-08-02 验收时指出）。
    private let nativeDockApplyItem = NSMenuItem()
    private let nativeDockApplyRow = NativeDockApplyRowView()
    private let openNativeDockSettingsItem = NSMenuItem(title: String(localized: "Dock Settings…"), action: #selector(openNativeDockSettings), keyEquivalent: "")
    /// 「单/多屏模式 ▸」：二级子菜单，单屏 / 多屏两组（owner 2026-08-26 把这个
    /// 设置从设置窗口搬到菜单，不两边都放）。做成子菜单是为了**主菜单只多一行、高度恒定**——
    /// 屏幕数变化不会改主菜单高度，任务条那条按左上角定位的路径就不会漂。
    /// 整行的显隐只允许在 `prepareMenuForPresentation` 翻转（菜单开着时增删行的老规矩）。
    private let taskbarScreenItem = NSMenuItem(title: String(localized: "Single/Multi-Display Mode"), action: nil, keyEquivalent: "")
    /// Shown and hidden together with `taskbarScreenItem`: alone it would sit right under the
    /// separator above this block and draw two lines in a row.
    private let taskbarScreenSeparator = NSMenuItem.separator()
    /// **刻意不设 delegate**：`menuWillOpen` / `menuDidClose` 不区分 menu 参数，
    /// 子菜单一开一关会被当成主菜单开关，提前解除边缘自动隐藏抑制。内容改为在父菜单
    /// 显示前（`prepareMenuForPresentation`）建好。
    private let taskbarScreenMenu = NSMenu()
    /// 多屏模式下「在以下屏幕显示」的自定义行：点击直接切换且不关闭菜单，供连续勾选。
    private var multiDisplayToggleRows: [(uuid: String, item: NSMenuItem, view: MenuDisplayToggleRowView)] = []
    /// The parent row's icon, swapped from the main menu's own `willHighlight`.
    private let taskbarScreenParentIconSwapper = MenuGlassIconSwapper()
    /// Always present (rows must not be added or removed while the menu is up); state lands in
    /// `refreshTaskbarPreferenceStates`.
    private lazy var taskbarToggleTiles = MenuToggleTileRowView(specs: [
        MenuToggleTileSpec(glyph: .shelf, shortTitle: String(localized: "Shelf"), fullTitle: String(localized: "Show Shelf")) { [weak self] in self?.toggleShowShelf() },
        MenuToggleTileSpec(glyph: .trash, shortTitle: String(localized: "Trash"), fullTitle: String(localized: "Show Trash")) { [weak self] in self?.toggleShowTrash() },
        MenuToggleTileSpec(glyph: .hoverName, shortTitle: String(localized: "Name on Hover"), fullTitle: String(localized: "Show app name on hover")) { [weak self] in self?.toggleHoverName() },
        MenuToggleTileSpec(glyph: .avoidTaskbar, shortTitle: String(localized: "Avoid Taskbar"), fullTitle: String(localized: "Keep maximized windows above the taskbar")) { [weak self] in self?.toggleWindowLift() },
    ])
    private let nativeDockSliderView: PreferenceSliderMenuItemView
    private let edgeSliderView: PreferenceSliderMenuItemView
    /// Hat and row of the taskbar height slider; the same value as the grip on the bar.
    private let taskbarSizeSectionItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let taskbarSizeSliderView = TaskbarSizeMenuItemView(accessibilityTitle: String(localized: "Taskbar Size"))

    init(store: AppSettingsStore,
         menuBarIconStore: MenuBarIconStore,
         settingsCoordinator: SettingsCoordinator,
         isAccessibilityTrusted: @escaping () -> Bool,
         onShowDebugConsole: @escaping () -> Void,
         onExportDebugSnapshot: @escaping () -> Void,
         onShowSettings: @escaping () -> Void,
         onMenuVisibilityChanged: @escaping (Bool) -> Void = { _ in },
         onQuit: @escaping TerminationScheduler,
         hotKeyGlyphs: @escaping () -> String,
         isToggleHotKeyRegistered: @escaping () -> Bool = { false },
         connectedScreens: @escaping () -> [(uuid: String, title: String)] = { [] },
         promptQuit: @escaping @MainActor () async -> QuitChoice = StatusMenuController.presentQuitPrompt,
         showError: @escaping @MainActor (String, String) async -> Void = StatusMenuController.presentError) {
        self.store = store
        self.menuBarIconStore = menuBarIconStore
        self.settingsCoordinator = settingsCoordinator
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.onShowDebugConsole = onShowDebugConsole
        self.onExportDebugSnapshot = onExportDebugSnapshot
        self.onShowSettings = onShowSettings
        self.onMenuVisibilityChanged = onMenuVisibilityChanged
        self.onQuit = onQuit
        self.promptQuit = promptQuit
        self.showError = showError
        self.hotKeyGlyphs = hotKeyGlyphs
        self.isToggleHotKeyRegistered = isToggleHotKeyRegistered
        self.connectedScreens = connectedScreens
        nativeDockSliderView = PreferenceSliderMenuItemView(accessibilityTitle: String(localized: "Dock wake delay"))
        edgeSliderView = PreferenceSliderMenuItemView(accessibilityTitle: String(localized: "Tungsten Edge wake delay"))
        super.init()
        configureStatusItem()
        configureMenu()
        refreshCheckmarks()
        refreshUpdateItem()
        // 钨极滑块是即时生效的本地值：⌥⇧⌘D、设置窗口都可能在菜单开着时改它，滑块要跟着动。
        // sink 用 publisher 发出的新值：@Published 在赋值完成前发布，此刻回读 store 是旧值。
        //
        // 系统 Dock 组刻意**没有**同款订阅：草稿在松手写进系统之前系统没变，滑块就不该动。
        // 它的位置由 menuWillOpen 与提交完成后各同步一次。
        edgeDelaySubscription = store.$edgeAutoHideDelay
            .removeDuplicates()
            .sink { [weak self] delay in
                self?.edgeSliderView.sync(delay: delay)
            }
        // 更新提示要在**菜单关着**的时候就出现在图标上——那是它存在的全部意义，
        // 所以不能等 `menuWillOpen`。`objectWillChange` 在赋值完成前发出，
        // 隔一轮再读才拿得到新值（同上面那条注释的理由）。
        pendingUpdateSubscription = settingsCoordinator.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.refreshStatusItemBadge()
                self.refreshUpdateItem()
            }
        menuBarIconSubscription = menuBarIconStore.$state.sink { [weak self] state in
            guard let self else { return }
            self.setStatusImage(self.menuBarIconStore.statusImage(for: state))
        }
        refreshSystemTruth()
        // 屏幕列表只在拔插时重算一次，菜单打开时读缓存（见 connectedScreensCache）。
        connectedScreensCache = connectedScreens()
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.connectedScreensCache = self.connectedScreens()
            }
        }
    }

    deinit {
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
        }
    }

    private func configureStatusItem() {
        statusItem.menu = menu
    }

    private func configureMenu() {
        menu.delegate = self

        permissionWarningItem.target = self
        permissionWarningItem.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: String(localized: "Warning"))
        permissionWarningItem.isHidden = true
        permissionWarningSeparator.isHidden = true
        menu.addItem(permissionWarningItem)
        menu.addItem(permissionWarningSeparator)

        // 登录时启动 = 菜单第一项（owner 2026-08-24 定；权限警告只在异常态出现，不算数）。
        launchAtLoginItem.target = self
        menu.addItem(launchAtLoginItem)
        openLoginItemsSettingsItem.target = self
        menu.addItem(openLoginItemsSettingsItem)
        menu.addItem(.separator())

        // 钨极组排在系统 Dock 组之前——这是钨极自己的菜单，自家的设置在前。
        // 两组都有独立的静态组标题当"帽子"：从前只有系统 Dock 有，整个菜单只有一顶帽子在上面，
        // 于是它下面的钨极命令看起来也归它管（owner 2026-08-03 反馈）。
        edgeSectionItem.view = edgeSectionHeader
        edgeSectionItem.isEnabled = false
        menu.addItem(edgeSectionItem)

        // 钨极滑块即时生效：每拖一格就写进 store。但**光写值看不到效果**——
        // 菜单一打开就设了 `taskbarMenuOpen` 抑制器，任务条被强制保持可见、不许隐藏，
        // 于是拖到 0.5s 也纹丝不动，得关掉菜单才看见（owner 2026-08-03 报的"要取消菜单栏才生效"）。
        //
        // 所以**动了这条滑块就解除抑制**，让任务条按新档位真的动起来：碰滑块 = 要求看效果。
        // 没碰滑块时抑制照旧，菜单开着发呆任务条不会从菜单底下缩掉。
        //
        // **但任务条右键弹出的菜单例外**：它锚在任务条上沿，任务条一缩菜单就悬在半空，
        // 比看不到效果更难受（owner 2026-08-03）。那条路径只写值、不解除抑制，
        // 关掉菜单即生效。`menuDidClose` 之后还会再调一次 false，幂等。
        edgeSliderView.onDelayChange = { [weak self, weak store] delay in
            store?.setEdgeAutoHideDelay(delay)
            guard let self, !self.isPresentedFromTaskbar else { return }
            self.onMenuVisibilityChanged(false)
        }
        let edgeItem = NSMenuItem()
        edgeItem.view = edgeSliderView
        menu.addItem(edgeItem)

        // Live on both entry points, the taskbar-anchored menu included: the bar grows under
        // the menu or leaves a gap below it, but never disappears from under it the way a
        // wake-delay change could.
        taskbarSizeSectionItem.attributedTitle = Self.sectionTitle(String(localized: "Taskbar Size"))
        taskbarSizeSectionItem.isEnabled = false
        menu.addItem(taskbarSizeSectionItem)
        taskbarSizeSliderView.onEditingBegan = { [weak self] in
            self?.settingsCoordinator.beginTaskbarHeightEditing()
        }
        taskbarSizeSliderView.onEditingEnded = { [weak self] token in
            self?.settingsCoordinator.endTaskbarHeightEditing(token: token)
        }
        taskbarSizeSliderView.onHeightChange = { [weak self] height, token in
            self?.settingsCoordinator.setTaskbarHeight(height, token: token)
        }
        let taskbarSizeItem = NSMenuItem()
        taskbarSizeItem.view = taskbarSizeSliderView
        menu.addItem(taskbarSizeItem)
        menu.addItem(.separator())

        nativeDockSectionItem.view = nativeDockSectionHeader
        nativeDockSectionItem.isEnabled = false
        menu.addItem(nativeDockSectionItem)

        // 系统 Dock 滑块**不接** store：`setNativeDockAutoHideDelay` 一调用就把 active + remembered
        // 一起落盘，而系统那边要等用户点确认行才写，拖到一半的值不该变成持久状态。
        // onDraftChange 只用来刷新确认行，不碰任何持久状态。
        nativeDockSliderView.onDraftChange = { [weak self] draft in
            self?.refreshNativeDockApplyItem(draft: draft)
        }
        nativeDockSliderView.onDelayCommit = { [weak self] target in
            self?.scheduleNativeDockWrite(target: target)
        }
        let nativeDockSliderItem = NSMenuItem()
        nativeDockSliderItem.view = nativeDockSliderView
        menu.addItem(nativeDockSliderItem)

        nativeDockApplyRow.onApply = { [weak self] in
            self?.applyNativeDockDelay()
        }
        nativeDockApplyItem.view = nativeDockApplyRow
        nativeDockApplyItem.isHidden = true
        menu.addItem(nativeDockApplyItem)

        menu.addItem(.separator())

        // 任务条自身的五项（owner 2026-09-01，当天两次拍板的结果）：**独立成块、不挂组标题**，
        // 排在两条唤醒滑块之后。先并进钨极组试过，owner 看实机后要它离开滑块自成一块。
        // 没有帽子，就靠上下两条分隔线与前后区分——所以这一块**不要再插别的东西**：
        // 一旦混进与任务条无关的行，读者就只能靠文案自己猜它归谁管了。
        // `taskbarScreenItem` 的显隐仍只在 `prepareMenuForPresentation` 翻转
        //（菜单在屏时增删行会让任务条弹出路径的锚点漂移）。
        taskbarScreenMenu.delegate = self
        taskbarScreenItem.submenu = taskbarScreenMenu
        taskbarScreenItem.isHidden = true
        menu.addItem(taskbarScreenItem)
        taskbarScreenSeparator.isHidden = true
        menu.addItem(taskbarScreenSeparator)

        let taskbarTogglesItem = NSMenuItem()
        taskbarTogglesItem.view = taskbarToggleTiles
        menu.addItem(taskbarTogglesItem)
        menu.addItem(.separator())
        #if DEBUG
        let debugMenu = NSMenu()
        let showDebug = NSMenuItem(title: String(localized: "Show Debug Console"), action: #selector(showDebugConsole), keyEquivalent: "")
        showDebug.target = self
        debugMenu.addItem(showDebug)
        let exportSnapshot = NSMenuItem(title: String(localized: "Export Taskbar Snapshot"), action: #selector(exportDebugSnapshot), keyEquivalent: "")
        exportSnapshot.target = self
        debugMenu.addItem(exportSnapshot)
        let debugItem = NSMenuItem(title: String(localized: "Debug"), action: nil, keyEquivalent: "")
        debugItem.submenu = debugMenu
        menu.addItem(debugItem)
        menu.addItem(.separator())
        #endif

        // 「设置…」和「退出」归为底部一组（owner 2026-08-03）：菜单栏应用的普遍习惯是
        // 把这类"进另一个界面"的入口放在下面，上面留给随手切的开关。
        settingsItem.target = self
        settingsItem.keyEquivalentModifierMask = [.command]
        menu.addItem(settingsItem)

        // 和「设置…」并列：两条都是"打开另一个界面"。它因此离开了系统 Dock 组
        //（owner 2026-08-03；原先它是那组的末行，和下一组的首行看起来像一对）。
        openNativeDockSettingsItem.target = self
        menu.addItem(openNativeDockSettingsItem)

        updateItem.target = self
        menu.addItem(updateItem)

        let quitItem = NSMenuItem(title: String(localized: "Quit Tungsten Edge"), action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }


    /// 任务条 / 胶囊右键的弹出入口。
    ///
    /// 和状态栏图标**共用同一个 `NSMenu` 实例**：菜单里的两条滑块和确认按钮是有状态的自绘 NSView，
    /// 克隆一份会立刻出现"两个滑块各记各的草稿"。`menuWillOpen` 的既有逻辑（回灌系统 Dock 真值、
    /// 刷新勾选、丢弃未确认草稿）走的是同一个 delegate，所以两个入口行为完全一致。
    func popUpFromTaskbar(with event: NSEvent, in view: NSView) {
        // 自己算锚点，让菜单**底边贴任务条上沿**、左边对齐鼠标——像右键系统程序坞那样浮在条的
        // 上方，不遮挡它。交给 `NSMenu.popUpContextMenu` 自动翻转的话，实测菜单底边会落在鼠标
        // 下方 28pt，把整条任务条盖住（owner 2026-08-03 反馈"不跟手"的一半原因）。
        //
        // `MenuHostNSView` 是普通 NSView（`isFlipped == false`，原点在左下），它铺满任务条
        // 可视区，所以 `bounds.maxY` 就是任务条上沿；`popUp(positioning:at:in:)` 把菜单
        // **左上角**放在给定点，于是再往上抬一个菜单高度。
        isPresentedFromTaskbar = true
        prepareMenuForPresentation()
        isPreparedForTaskbarPresentation = true
        let local = view.convert(event.locationInWindow, from: nil)
        let anchor = NSPoint(x: local.x, y: view.bounds.maxY + menu.size.height)
        menu.popUp(positioning: nil, at: anchor, in: view)
        isPreparedForTaskbarPresentation = false
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === taskbarScreenMenu {
            multiDisplayToggleRows.forEach { $0.view.clearHover() }
            return
        }
        guard menu === self.menu else { return }
        isMenuOpen = false
        isPresentedFromTaskbar = false
        multiDisplayToggleRows.forEach { $0.view.clearHover() }
        // A menu dismissed mid-drag must not leave the bars in the resize transaction.
        taskbarSizeSliderView.finishEditing()
        onMenuVisibilityChanged(false)
        // 关闭后再预热一次；所有结果只进缓存，供下次展示直接使用。
        refreshSystemTruth()
    }

    /// Backstop for the tile row's own `mouseExited`, which a fast pointer can skip: the menu
    /// always moves its highlight off the row once the pointer is elsewhere.
    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        if menu === taskbarScreenMenu {
            for row in multiDisplayToggleRows where row.view !== item?.view {
                row.view.clearHover()
            }
            return
        }
        guard menu === self.menu else { return }
        if item?.view !== taskbarToggleTiles {
            taskbarToggleTiles.clearHover()
        }
        taskbarScreenParentIconSwapper.highlight(item)
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        isMenuOpen = true
        onMenuVisibilityChanged(true)
        if !isPreparedForTaskbarPresentation {
            prepareMenuForPresentation()
        }
        isPreparedForTaskbarPresentation = false
        refreshSystemTruth()
    }

    /// 只读本地缓存并同步 AppKit 对象，不执行任何系统 I/O。
    /// 任务条入口会在量 `menu.size` 前先走这里，确保锚点使用本次真实高度。
    private func prepareMenuForPresentation() {
        let granted = isAccessibilityTrusted()
        permissionWarningItem.isHidden = granted
        permissionWarningSeparator.isHidden = granted
        refreshCheckmarks()
        refreshUpdateItem()
        // 没点确认就关菜单 = 作废：什么都不写，下次打开一切从系统真值重新起步。
        // （否则「随手拨一下看看」也会招来一次 killall Dock——关个菜单屏幕突然闪一下，
        // 正是这次要消除的怪异感。）
        //
        // **作废放在「打开时」而不是 `menuDidClose`**，是为了不依赖确认控件的形态。
        // 现在的确认是自定义 view 里的 `NSButton`，action 直接发送，放哪儿都安全；
        // 但只要有人把它改回普通 `NSMenuItem`，`menuDidClose` 就会变成陷阱——AppKit 的顺序是
        // 先关菜单、`menuDidClose` 回调、**然后**才发送菜单项 action，草稿会赶在确认之前
        // 被清空，`commitDraft()` 拿到 nil，整个确认功能静默失效（本轮踩过并修掉）。
        nativeDockSliderView.discardDraft()
        nativeDockSliderView.sync(delay: store.nativeDockAutoHideDelay)
        nativeDockApplyItem.isHidden = true
        edgeSliderView.sync(delay: store.edgeAutoHideDelay)
        taskbarSizeSliderView.sync(height: store.dockPanelHeight)
        refreshEdgeSectionTitle()
        rebuildTaskbarScreenMenu()
    }

    /// The icon rides inside the title as a text attachment: on macOS 27 this menu draws no
    /// `NSMenuItem.image` at all, and a custom view would lose keyboard selection and the native
    /// submenu. Re-rendered on every open so it follows light / dark.
    private func applyTaskbarScreenItemTitle() {
        let title = String(localized: "Single/Multi-Display Mode")
        let text = NSAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        taskbarScreenParentIconSwapper.removeAll()
        if !taskbarScreenParentIconSwapper.attach(.displays, before: text, isDark: isMenuDark, to: taskbarScreenItem) {
            taskbarScreenItem.title = title
        }
    }

    private var isMenuDark: Bool {
        (menu.appearance ?? NSApp.effectiveAppearance).bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    /// 重建「单/多屏模式 ▸」。**只从 `prepareMenuForPresentation` 调**——它是唯一
    /// 允许改行显隐的路径（菜单在屏时增删行会让任务条锚点漂移）。
    private func rebuildTaskbarScreenMenu() {
        let presentation = TaskbarScreenMenuPresentation(
            placement: store.taskbarScreenPlacement,
            connectedScreens: connectedScreensCache,
            excludedMultiDisplayUUIDs: store.multiDisplayExcludedDisplayUUIDs
        )
        taskbarScreenItem.isHidden = presentation.isHidden
        taskbarScreenSeparator.isHidden = presentation.isHidden
        if !presentation.isHidden {
            applyTaskbarScreenItemTitle()
        }
        taskbarScreenMenu.removeAllItems()
        multiDisplayToggleRows.removeAll()
        let checkedMultiDisplayCount = presentation.items.filter {
            if case .multiDisplayScreen = $0.selection { return $0.isChecked }
            return false
        }.count
        for row in presentation.rows {
            switch row {
            case .header(let title):
                // 组标题同主菜单那两条：disabled + attributedTitle（二级标签色），不设 keyEquivalent。
                let header = NSMenuItem(title: "", action: nil, keyEquivalent: "")
                header.attributedTitle = Self.sectionTitle(title)
                header.isEnabled = false
                taskbarScreenMenu.addItem(header)
            case .separator:
                taskbarScreenMenu.addItem(.separator())
            case .option(let item):
                if case .multiDisplayScreen(let uuid) = item.selection {
                    let isInteractive = !item.isChecked || checkedMultiDisplayCount > 1
                    let rowView = MenuDisplayToggleRowView(
                        title: item.title,
                        isChecked: item.isChecked,
                        isInteractive: isInteractive
                    ) { [weak self] in
                        self?.toggleMultiDisplayScreenInPlace(uuid: uuid)
                    }
                    let menuItem = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
                    menuItem.representedObject = item.selection.token
                    menuItem.state = item.isChecked ? .on : .off
                    menuItem.view = rowView
                    multiDisplayToggleRows.append((uuid: uuid, item: menuItem, view: rowView))
                    taskbarScreenMenu.addItem(menuItem)
                    continue
                }
                let menuItem = NSMenuItem(
                    title: item.title,
                    action: #selector(selectTaskbarScreen(_:)),
                    keyEquivalent: ""
                )
                menuItem.target = self
                // 选择以 token 字符串走 representedObject。**不能用 ClosureMenuItem**：
                // `AppMenuFragments.swift` 只编进 app target，本文件在测试 target 也编译。
                menuItem.representedObject = item.selection.token
                menuItem.state = item.isChecked ? .on : .off
                // Options sit one step in from their group header.
                menuItem.indentationLevel = 1
                // Same line, not `NSMenuItem.subtitle`: a subtitle makes the row taller than its siblings.
                if let hint = item.hint {
                    menuItem.attributedTitle = Self.titleWithHint(
                        item.title,
                        hint,
                        alignedAfter: TaskbarScreenMenuPresentation.pinnedTitlePrefix
                    )
                }
                taskbarScreenMenu.addItem(menuItem)
            }
        }
    }

    private func toggleMultiDisplayScreenInPlace(uuid: String) {
        store.toggleMultiDisplayScreen(
            uuid: uuid,
            connectedUUIDs: connectedScreensCache.map(\.uuid)
        )
        refreshMultiDisplayScreenToggleViews()
    }

    private func refreshMultiDisplayScreenToggleViews() {
        let activeUUIDs = Set(TaskbarDisplaySet.activeDisplayKeys(
            connectedKeys: connectedScreensCache.map(\.uuid),
            excludedMultiDisplayKeys: store.multiDisplayExcludedDisplayUUIDs
        ))
        let checkedCount = activeUUIDs.count
        for row in multiDisplayToggleRows {
            let checked = activeUUIDs.contains(row.uuid)
            row.item.state = checked ? .on : .off
            row.view.isChecked = checked
            row.view.isInteractive = !checked || checkedCount > 1
        }
    }

    /// 系统读取在服务专用队列执行。任务条菜单按左上角定位，显示后改高度会让底边漂移，
    /// 所以那条路径只更新缓存；状态栏菜单没有这个锚点约束，可以就地吸收新真值。
    /// （登录项那半 2026-08-24 随去重删过一轮，owner 复议登录项回菜单后一并恢复。）
    private func refreshSystemTruth() {
        systemTruthRefreshTask?.cancel()
        let settingsCoordinator = settingsCoordinator
        systemTruthRefreshTask = Task { @MainActor [weak self] in
            async let launchAccepted = settingsCoordinator.refreshLaunchAtLoginState()
            async let nativeDockAccepted = settingsCoordinator.reconcileNativeDockMirror()
            let accepted = await (launchAccepted, nativeDockAccepted)
            guard let self,
                  !Task.isCancelled,
                  self.isMenuOpen,
                  !self.isPresentedFromTaskbar else { return }
            if accepted.0 {
                self.refreshCheckmarks(allowsLayoutChange: false)
            }
            // 滑块只在用户还没开始拖的时候才跟着真值走——正在拖的手不能被跳一下。
            if accepted.1, !self.nativeDockSliderView.hasDraft {
                self.nativeDockSliderView.sync(delay: self.store.nativeDockAutoHideDelay)
            }
        }
    }

    /// 组标题**不设 `keyEquivalent`**：禁用行设了会被菜单捕获，还会让它看起来能点。
    /// ⌥⇧⌘D 只以纯文字写进标题，且只在 Carbon 注册成功时才提——注册失败时按不出来，写上去是骗人。
    private func refreshEdgeSectionTitle() {
        edgeSectionHeader.updateTitle(
            AutoHideToggleMenuModel.edgeSectionTitle(
                isHotKeyRegistered: isToggleHotKeyRegistered(),
                glyphs: hotKeyGlyphs()
            )
        )
    }

    /// 草稿与已生效值不同才浮出确认行。已生效值取本地镜像——`menuWillOpen` 刚把它对齐过系统真值。
    private func refreshNativeDockApplyItem(draft: Double) {
        let shouldShow = AutoHideToggleMenuModel.shouldShowNativeApply(
            draft: draft,
            applied: store.nativeDockAutoHideDelay
        )
        nativeDockApplyItem.isHidden = !shouldShow
        if shouldShow {
            // 按钮标题恒为「应用」，目标档位只进 accessibility——滑块上已经用数值和端点圆点
            // 表达过一次，按钮里再重复反而挤；但 VoiceOver 只听得到这一句，必须带上档位。
            nativeDockApplyRow.updateTarget(description: AutoHideToggleMenuModel.nativeApplyTitle(draft: draft))
            // 上一轮可能停在 hover 态，而这一轮浮出时鼠标还在滑块上，不在按钮上。
            nativeDockApplyRow.resetInteractionState()
        }
    }

    private func applyNativeDockDelay() {
        nativeDockSliderView.commitDraft()
    }

    @objc private func openNativeDockSettings() {
        guard settingsCoordinator.openNativeDockSettings() else {
            Task { @MainActor in
                await showError(
                    String(localized: "Can’t Open Dock Settings"),
                    String(localized: "Open System Settings and go to Desktop & Dock (on macOS 12, Dock & Menu Bar).")
                )
            }
            return
        }
    }

    /// `allowsLayoutChange` = 本次刷新可不可以增删菜单行。展示前（`prepareMenuForPresentation`）
    /// 可以，异步真值回来时**不可以**——理由见 `refreshLaunchAtLoginState`。
    private func refreshCheckmarks(allowsLayoutChange: Bool = true) {
        refreshLaunchAtLoginState(allowsLayoutChange: allowsLayoutChange)
        refreshTaskbarPreferenceStates()
    }

    /// The four taskbar tiles. Only flips tile state — no rows added, removed or hidden — so it is
    /// safe while the menu is tracking (not bound by `allowsLayoutChange`).
    private func refreshTaskbarPreferenceStates() {
        taskbarToggleTiles.setStates([
            store.showShelf,
            store.showTrash,
            store.hoverStyle.isExpressive,
            store.windowLiftEnabled,
        ])
    }

    private func refreshLaunchAtLoginState(allowsLayoutChange: Bool) {
        let presentation = LaunchAtLoginMenuPresentation(state: settingsCoordinator.launchAtLoginState)
        launchAtLoginItem.title = presentation.title
        launchAtLoginItem.state = presentation.isChecked ? .on : .off
        launchAtLoginItem.isEnabled = presentation.isEnabled
        // 菜单已经在屏幕上时**只改文字与勾选，绝不增删行**。登录项处于 `.requiresApproval`
        //（刚注册、等系统设置里批准）时这一行会冒出来，异步真值回来得晚，行一多菜单高度就变——
        // 用户看到的是"内容自己跳了一下"，而任务条那条路径按左上角定位，高度一变底边还会漂。
        // 迟一轮不要紧：下次 `prepareMenuForPresentation` 在菜单显示**之前**会补上。
        guard allowsLayoutChange else { return }
        openLoginItemsSettingsItem.isHidden = !presentation.showsSettingsItem
    }

    /// The only refresh of `updateItem`; text and enabled state only, so it is safe while the
    /// menu is open.
    private func refreshUpdateItem() {
        if let version = settingsCoordinator.pendingUpdateVersion {
            // Already downloaded → the click re-opens Sparkle's window whose main button relaunches.
            let isReady = settingsCoordinator.isPendingUpdateReadyToInstall
            let title = isReady
                ? String(format: String(localized: "Restart to Update to %@…"), version)
                : String(format: String(localized: "Install %@…"), version)
            updateItem.title = title
            updateItem.attributedTitle = Self.pendingUpdateTitle(title)
            // VoiceOver should read the action, not the decorative dot.
            updateItem.setAccessibilityLabel(
                isReady
                    ? String(format: String(localized: "Restart to update to %@ — update downloaded"), version)
                    : String(format: String(localized: "Install %@ — update available"), version)
            )
        } else {
            // ⚠️ attributedTitle must go back to nil: while it is set, assigning `title` does
            // nothing and the row stays frozen on the last version number.
            updateItem.attributedTitle = nil
            updateItem.title = String(localized: "Check for Updates…")
            updateItem.setAccessibilityLabel(nil)
        }
        // Sparkle owns availability: it reports false while a check, download or install runs.
        updateItem.isEnabled = settingsCoordinator.canCheckForUpdates
    }

    /// Disabled native submenu headings keep their secondary colour; the two main headings
    /// use MenuStaticSectionHeaderView so AppKit cannot further fade their label colour.
    private static func sectionTitle(_ text: String) -> NSAttributedString {
        NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.menuFont(ofSize: 0),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
    }

    /// Title followed by grey hint text on the same line. The hint starts where the screen name
    /// starts on the rows below (`prefix` = 「固定在 」): the gap after the title is one space
    /// kerned out by however much narrower the title is than the prefix. A title wider than the
    /// prefix (English) just gets the plain space.
    /// Fonts and colours must be explicit, same as `sectionTitle` — an attributed title without
    /// them falls back to black at the default size and vanishes in dark menus.
    private static func titleWithHint(_ title: String, _ hint: String, alignedAfter prefix: String) -> NSAttributedString {
        let titleAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.menuFont(ofSize: 0),
            .foregroundColor: NSColor.labelColor
        ]
        // Measured without trailing whitespace on either side, so both widths mean the same thing.
        let prefixWidth = (prefix.trimmingCharacters(in: .whitespaces) as NSString).size(withAttributes: titleAttributes).width
        let titleWidth = (title as NSString).size(withAttributes: titleAttributes).width
        var gapAttributes = titleAttributes
        gapAttributes[.kern] = max(0, prefixWidth - titleWidth)
        let text = NSMutableAttributedString(string: title, attributes: titleAttributes)
        text.append(NSAttributedString(string: " ", attributes: gapAttributes))
        text.append(NSAttributedString(
            string: hint,
            attributes: [
                .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.tertiaryLabelColor
            ]
        ))
        return text
    }

    /// 「安装 X.Y.Z…」+ 右上角一个红点。
    ///
    /// ⚠️ **标题部分必须显式给颜色和字体**：`attributedTitle` 不给就是死黑 + 系统默认字号，
    /// 深色菜单下直接看不见。红点这里可以是真红色——菜单背景不是菜单栏，
    /// 没有菜单栏图标那条 template 反色的约束（那一条见 `statusItemImage(badged:)`）。
    private static func pendingUpdateTitle(_ title: String) -> NSAttributedString {
        let text = NSMutableAttributedString(
            string: title,
            attributes: [
                .font: NSFont.menuFont(ofSize: 0),
                .foregroundColor: NSColor.labelColor
            ]
        )
        text.append(NSAttributedString(
            string: "●",
            attributes: [
                .font: NSFont.systemFont(ofSize: 7),
                .foregroundColor: NSColor.systemRed,
                // 抬到文字右上角，贴着最后一个字符——owner 画的就是这个位置。
                .baselineOffset: 5
            ]
        ))
        return text
    }

    /// 菜单栏图标：有待装的新版时点一个小圆点。
    ///
    /// **必须和菜单项分开刷**——菜单项只在菜单将开时同步，而这个点的全部意义就是
    /// 「菜单没打开时也看得见」。所以它挂在 `settingsCoordinator` 的变更订阅上。
    private func refreshStatusItemBadge() {
        let image = settingsCoordinator.pendingUpdateVersion == nil ? statusImage : badgedStatusImage
        if statusItem.button?.image !== image { statusItem.button?.image = image }
    }

    private func setStatusImage(_ image: NSImage?) {
        if let image, statusImage !== image {
            image.isTemplate = true
            image.accessibilityDescription = "Tungsten Edge"
            statusImage = image
            badgedStatusImage = MenuBarIconAssets.badged(image)
        }
        refreshStatusItemBadge()
    }

    @objc private func toggleLaunchAtLogin() {
        guard let enable = LaunchAtLoginMenuModel.requestedEnabledValue(afterSelecting: settingsCoordinator.launchAtLoginState) else { return }
        if case .failure(let error) = settingsCoordinator.setLaunchAtLogin(enable) {
            let message = error.localizedDescription
            Task { @MainActor in
                await showError(String(localized: "Couldn’t Change Open at Login"), message)
            }
        }
        refreshCheckmarks()
    }

    @objc private func selectTaskbarScreen(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? String,
              let selection = TaskbarScreenMenuPresentation.Selection(token: token) else { return }
        switch selection {
        case .followMouse:
            store.setTaskbarScreenPlacement(.followMouse)
        case .allScreens:
            store.setTaskbarScreenPlacement(.allScreens)
        case .allScreensPerDisplay:
            store.setTaskbarScreenPlacement(.allScreensPerDisplay)
        case .multiDisplayScreen(let uuid):
            store.toggleMultiDisplayScreen(
                uuid: uuid,
                connectedUUIDs: connectedScreensCache.map(\.uuid)
            )
        case .screen(let uuid):
            // name 只是展示快照：在场屏取去重后的展示名；重选那块断开的屏时沿用旧快照。
            let name = connectedScreensCache.first(where: { $0.uuid == uuid })?.title
                ?? store.taskbarScreenPlacement.pinnedSelection?.name
                ?? ""
            store.setTaskbarScreenPlacement(.pinned(PinnedScreenSelection(uuid: uuid, name: name)))
        }
    }

    // Tiles fire with the menu still open, so they refresh only their own state: the full
    // `refreshCheckmarks()` may show or hide rows, which must not happen while the menu tracks.
    private func toggleShowShelf() {
        store.setShowShelf(!store.showShelf)
        refreshTaskbarPreferenceStates()
    }

    private func toggleShowTrash() {
        store.setShowTrash(!store.showTrash)
        refreshTaskbarPreferenceStates()
    }

    /// 悬停显示应用名 = `hoverStyle` 的两档（`.standard` 显示 / `.quiet` 不显示），
    /// 不是独立的布尔字段——设置窗口那版也是这么读写的，别在这里另开一个镜像。
    private func toggleHoverName() {
        store.setHoverStyle(store.hoverStyle.isExpressive ? .quiet : .standard)
        refreshTaskbarPreferenceStates()
    }

    private func toggleWindowLift() {
        store.setWindowLiftEnabled(!store.windowLiftEnabled)
        refreshTaskbarPreferenceStates()
    }

    @objc private func openLoginItemsSettings() {
        settingsCoordinator.openLoginItemsSettings()
    }

    /// Sparkle 自带全套结果界面，而且用户主动发起的检查它保证会置前，
    /// 所以这里既不用 `NSAlert`、也不用 `runModalInForeground`。
    /// This one menu row handles manual checks, available updates and ready-to-restart updates.
    /// For a prepared update, Sparkle resumes the installer instead of checking the feed.
    @objc private func checkForUpdates() {
        menu.cancelTrackingWithoutAnimation()
        settingsCoordinator.checkForUpdates()
    }

    @objc private func openAccessibilitySettings() {
        guard let url = AccessibilitySettingsLink.url else { return }
        NSWorkspace.shared.open(url)
    }

    /// Close the menu before scheduling the write for the next turn: it ends with
    /// `killall Dock`, and the menu should not stay open while the system Dock restarts.
    private func scheduleNativeDockWrite(target: Double) {
        menu.cancelTrackingWithoutAnimation()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.settingsCoordinator.applyNativeDock(target: target)
            self.nativeDockSliderView.sync(delay: outcome.resolvedDelay)
            self.nativeDockApplyItem.isHidden = true
            if let error = outcome.error {
                await self.showError(String(localized: "Couldn’t Change Dock Settings"), error.localizedDescription)
            }
        }
    }

    private static func presentError(title: String, message: String) async {
        await MainRunLoop.run {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = title
            alert.informativeText = message
            alert.addButton(withTitle: String(localized: "OK"))
            _ = Self.runModalInForeground(alert)
        }
    }

    /// 钨极是 `.accessory` 应用（无程序坞图标）。这类应用直接 `runModal()` 时**不会**把自己
    /// 带到前台，弹窗会落在当前前台应用的窗口后面——用户点了菜单项却看不到任何反应，
    /// 表现和「功能坏了」完全一样（真实用户就是这么报的「检查更新失效」）。
    /// 只要前台有任何窗口就中招，也就是几乎总是中招。
    ///
    /// `AppDelegate` 里每个 `runModal()` / 面板展示之前都调了 `NSApp.activate`，
    /// 唯独状态菜单这四处漏了。所有弹窗一律走这里，别再各自 `runModal()`。
    @discardableResult
    private static func runModalInForeground(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }

    @objc private func showDebugConsole() { onShowDebugConsole() }
    @objc private func exportDebugSnapshot() { onExportDebugSnapshot() }
    @objc private func showSettings() {
        menu.cancelTrackingWithoutAnimation()
        DispatchQueue.main.async { [onShowSettings] in onShowSettings() }
    }
    @objc private func quit() {
        Task { @MainActor [weak self] in
            await self?.quitFromMenu()
        }
    }

    func quitFromMenu() async {
        guard !quitInFlight else { return }
        quitInFlight = true
        menu.cancelTrackingWithoutAnimation()
        guard await settingsCoordinator.shouldPromptNativeDockRestoreOnQuit() else {
            scheduleTermination()
            return
        }

        while true {
            switch await promptQuit() {
            case .restore:
                let outcome = await settingsCoordinator.restoreNativeDockAutohide()
                if let error = outcome.error {
                    await showError(String(localized: "Couldn’t Change Dock Settings"), error.localizedDescription)
                    continue
                }
                scheduleTermination()
            case .quitWithoutRestoring(let suppressPrompt):
                if suppressPrompt {
                    store.setSuppressQuitRestorePrompt(true)
                }
                scheduleTermination()
            case .cancel:
                quitInFlight = false
            }
            return
        }
    }

    private func scheduleTermination() {
        onQuit { [weak self] in self?.quitInFlight = false }
    }

    private static func presentQuitPrompt() async -> QuitChoice {
        await MainRunLoop.run {
            let alert = NSAlert()
            alert.messageText = String(localized: "Restore System Dock Settings?")
            alert.addButton(withTitle: String(localized: "Restore Dock & Quit"))
            alert.addButton(withTitle: String(localized: "Quit Without Restoring")).keyEquivalent = ""
            alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
            alert.showsSuppressionButton = true

            switch Self.runModalInForeground(alert) {
            case .alertFirstButtonReturn:
                return .restore
            case .alertSecondButtonReturn:
                return .quitWithoutRestoring(suppressPrompt: alert.suppressionButton?.state == .on)
            default:
                return .cancel
            }
        }
    }
}

/// Puts a glass icon in front of menu rows and draws it white while its row is highlighted (a
/// blue icon disappears on the menu's highlight). The icon decides at draw time; the title is
/// never set again while the menu is up, because re-setting a title on an open menu re-measures
/// the row a few points wider and the whole menu grows.
/// Only `willHighlight` and `menuDidClose` are implemented, so as a submenu's delegate it cannot
/// be mistaken for the main menu opening or closing.
@MainActor
final class MenuGlassIconSwapper: NSObject, NSMenuDelegate {
    private weak var highlightedItem: NSMenuItem?

    /// `false` where the icon cannot be drawn (macOS 12); the item is left untouched.
    func attach(_ glyph: MenuGlassGlyph, before text: NSAttributedString, isDark: Bool, to item: NSMenuItem) -> Bool {
        let iconSide: CGFloat = 18
        func bitmap(onHighlight: Bool) -> NSImage? {
            MenuGlassIconView(
                glyph: glyph,
                size: iconSide,
                tint: onHighlight ? .white : Color(nsColor: MenuGlassIconView.blue),
                darkGlass: Color(nsColor: MenuGlassIconView.darkGlassBlue),
                isDark: isDark,
                onHighlight: onHighlight
            ).bitmapImage()
        }
        guard let normal = bitmap(onHighlight: false), let highlighted = bitmap(onHighlight: true) else { return false }
        let icon = NSImage(size: NSSize(width: iconSide, height: iconSide), flipped: false) { [weak self, weak item] rect in
            let isHighlighted = item != nil && self?.highlightedItem === item
            (isHighlighted ? highlighted : normal).draw(in: rect)
            return true
        }
        // Drawn afresh every time: the handler is what picks the colour.
        icon.cacheMode = .never
        let font = NSFont.menuFont(ofSize: 0)
        let attachment = NSTextAttachment()
        attachment.image = icon
        attachment.bounds = NSRect(x: 0, y: (font.capHeight - iconSide) / 2, width: iconSide, height: iconSide)
        let title = NSMutableAttributedString(attachment: attachment)
        title.append(NSAttributedString(string: "  ", attributes: [.font: font]))
        title.append(text)
        item.attributedTitle = title
        return true
    }

    func removeAll() {
        highlightedItem = nil
    }

    /// Called before the menu redraws the rows whose highlight changes.
    func highlight(_ item: NSMenuItem?) {
        highlightedItem = item
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        highlight(item)
    }

    func menuDidClose(_ menu: NSMenu) {
        highlight(nil)
    }
}
