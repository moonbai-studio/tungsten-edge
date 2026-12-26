import Combine
import Foundation

struct NativeDockApplyOutcome {
    let resolvedDelay: Double
    let error: Error?
}

/// 改显隐快捷键失败的两种形态：纯校验拒绝（带理由）/ Carbon 注册失败（组合被别的应用占用等）。
enum HotKeyChangeError: Error, Equatable {
    case rejected(HotKeyShortcutRejection)
    case registrationFailed
}

/// 更新器的注入口。
///
/// ⚠️ **这个协议存在的理由是让 Sparkle 不进测试 target。** `SettingsCoordinator.swift`
/// 同时编进 App 和测试两个 target，而 `SparkleUpdateService` 要 `import Sparkle`；
/// 直接依赖具体类型会逼着测试 target 也去链接这个框架。和这个文件里其它三个服务
///（登录项 / 系统 Dock / 邮箱订阅）用协议注入是同一条理由。
@MainActor
protocol UpdateControlling: AnyObject {
    /// 现在能不能发起检查（正在检查 / 正在下载时为 false）。
    var canCheckForUpdates: Bool { get }
    /// 定时检查发现的、还等着用户处理的版本号（`nil` = 没有）。状态栏用它显示提示。
    var pendingUpdateVersion: String? { get }
    /// `pendingUpdateVersion` is downloaded and installs on relaunch.
    var isPendingUpdateReadyToInstall: Bool { get }
    var automaticallyChecksForUpdates: Bool { get set }
    var automaticallyDownloadsUpdates: Bool { get set }
    func checkForUpdates()
    /// 上面那些值变了就发一下，供上层转给界面。
    var changes: AnyPublisher<Void, Never> { get }
}

/// 状态栏菜单与设置窗口**共用**的动作层。
///
/// 职责刻意收窄到「会写到本 App 之外」的三件事：登录项、系统 Dock、检查更新。
/// 钨极自己的本地开关（中转站 / 悬停 / 避让 / 任务条大小 / 唤醒延迟）不经这里——
/// 它们是即时生效的本地值，两套界面直接观察同一个 `AppSettingsStore` 就不会脱节。
@MainActor
final class SettingsCoordinator: ObservableObject {
    /// 最近一次系统读取或本 App 成功写入的结果。系统 I/O 在服务的专用队列执行，
    /// 菜单与设置窗口先显示这份缓存，再异步刷新。
    @Published private(set) var launchAtLoginState: LaunchAtLoginState
    /// 同理：订阅按钮连点两下不能发两次请求。
    @Published private(set) var subscriptionState = SubscriptionSubmitState()
    /// 反馈发送按钮的在飞守卫，同上。
    @Published private(set) var feedbackState = FeedbackSubmitState()

    private let store: AppSettingsStore
    private let launchAtLoginService: LaunchAtLoginServicing
    private let nativeDockPreferencesService: NativeDockPreferencesServicing
    /// 更新走 Sparkle。**在飞守卫也归它**（`canCheckForUpdates`），所以这里不再自备一个——
    /// 原来那套 `UpdateCheckMenuState` 存在的理由是两套界面各有一个入口、各自守卫会发两次
    /// 请求；现在两套界面都问同一个 `SparkleUpdateService`，理由自动满足。
    private let updateService: any UpdateControlling
    private let subscriptionSubmitter: SubscriptionSubmitting
    private let feedbackSubmitter: FeedbackSubmitting
    /// 改键时的真实注册入口（AppDelegate 手里的 `GlobalHotKeyMonitor.update(shortcut:)`）。
    /// 闭包注入：monitor 归 AppDelegate 持有，临时副本（DMG）根本没有它。
    private let hotKeyRegistrar: (GlobalHotKeyShortcut) -> GlobalHotKeyMonitor.RegistrationStatus
    /// Injected by AppDelegate while the taskbar runs; both callbacks capture it weakly.
    var layoutSessionBeginHandler: ((TaskbarLayoutKind) -> UInt64)?
    var layoutSessionEndHandler: ((UInt64?) -> Void)?
    var layoutSessionAcceptsHandler: ((UInt64, TaskbarLayoutKind) -> Bool)?
    private var updateServiceSubscription: AnyCancellable?
    private var launchRefreshGeneration: UInt64 = 0
    private var nativeDockRefreshGeneration: UInt64 = 0
    private var nativeDockWriteInFlight = false

    init(
        store: AppSettingsStore,
        launchAtLoginService: LaunchAtLoginServicing,
        nativeDockPreferencesService: NativeDockPreferencesServicing,
        updateService: any UpdateControlling,
        subscriptionSubmitter: SubscriptionSubmitting,
        feedbackSubmitter: FeedbackSubmitting,
        hotKeyRegistrar: @escaping (GlobalHotKeyShortcut) -> GlobalHotKeyMonitor.RegistrationStatus
    ) {
        self.store = store
        self.launchAtLoginService = launchAtLoginService
        self.nativeDockPreferencesService = nativeDockPreferencesService
        self.updateService = updateService
        self.subscriptionSubmitter = subscriptionSubmitter
        self.feedbackSubmitter = feedbackSubmitter
        self.hotKeyRegistrar = hotKeyRegistrar
        // **镜像只作首帧种子，不是真值来源。** `SMAppService.mainApp.status` 是 XPC，
        // 放在 init 里同步读会把开销带进每一次界面构造；而每个展示入口（菜单 `menuWillOpen`、
        // 设置窗口 `present()`、`applicationDidBecomeActive`）都会立刻异步刷新，
        // 所以这里读本地镜像只是让第一帧有东西显示。
        //
        // 代价说清楚：用户在系统设置里改过登录项、而本 App 那时没运行的话，首帧勾选可能是错的
        // （`.requiresApproval` 也会先显示成 `.on`），一个刷新周期内自愈。**绝不能**因此
        // 把镜像当成长期真值——`launchAtLoginState` 的写入口只有 `refreshLaunchAtLoginState`
        // 与写成功后的乐观更新两处。
        launchAtLoginState = store.launchAtLogin ? .on : .off

        // `canCheckForUpdates` 住在 `SparkleUpdateService` 里，但两套界面观察的是本对象。
        // 把它的变更转发上来，调用方就不用同时盯两个 ObservableObject。
        // （这条通道只喂状态栏菜单和设置窗口，不碰任务条的渲染链路。）
        updateServiceSubscription = updateService.changes
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    // MARK: Taskbar height

    func beginTaskbarHeightEditing() -> UInt64? {
        layoutSessionBeginHandler?(.height)
    }

    func endTaskbarHeightEditing(token: UInt64?) {
        guard let token else { return }
        layoutSessionEndHandler?(token)
    }

    func setTaskbarHeight(_ height: DockPanelHeight, token: UInt64? = nil) {
        if let token,
           layoutSessionAcceptsHandler?(token, .height) == false { return }
        guard store.dockPanelHeight != height else { return }
        store.setDockPanelHeight(height)
    }

    func beginWindowLabelWidthEditing() -> UInt64? {
        layoutSessionBeginHandler?(.labelWidth)
    }

    func endWindowLabelWidthEditing(token: UInt64?) {
        guard let token else { return }
        layoutSessionEndHandler?(token)
    }

    func endLayoutEditing() { layoutSessionEndHandler?(nil) }

    func setWindowLabelWidth(_ width: WindowLabelWidth, token: UInt64? = nil) {
        if let token, layoutSessionAcceptsHandler?(token, .labelWidth) == false { return }
        store.setWindowLabelWidth(width)
    }

    func setAutomaticWindowLabelWidth(_ width: AutomaticWindowLabelWidth, token: UInt64? = nil) {
        if let token, layoutSessionAcceptsHandler?(token, .labelWidth) == false { return }
        store.setAutomaticWindowLabelWidth(width)
    }

    func setWindowLabelMode(_ mode: WindowLabelMode) { store.setWindowLabelMode(mode) }

    // MARK: 登录项

    /// 返回 false 表示结果已经过期或任务被取消，调用方不得用它刷新在屏 UI。
    @discardableResult
    func refreshLaunchAtLoginState() async -> Bool {
        launchRefreshGeneration &+= 1
        let generation = launchRefreshGeneration
        let next = await launchAtLoginService.currentState()
        guard !Task.isCancelled, generation == launchRefreshGeneration else { return false }
        if launchAtLoginState != next { launchAtLoginState = next }
        return true
    }

    /// 只有**写成功**才更新本地镜像：镜像存在的意义是「我们以为的状态」，
    /// 写失败时系统那边没变，镜像跟着变会让下次展示说谎。
    func setLaunchAtLogin(_ enabled: Bool) -> Result<Void, Error> {
        launchRefreshGeneration &+= 1
        do {
            try launchAtLoginService.setEnabled(enabled)
            store.setLaunchAtLogin(enabled)
            let optimistic: LaunchAtLoginState = enabled ? .on : .off
            if launchAtLoginState != optimistic { launchAtLoginState = optimistic }
            refreshLaunchAtLoginStateSoon()
            return .success(())
        } catch {
            refreshLaunchAtLoginStateSoon()
            return .failure(error)
        }
    }

    private func refreshLaunchAtLoginStateSoon() {
        Task { @MainActor [weak self] in
            _ = await self?.refreshLaunchAtLoginState()
        }
    }

    func openLoginItemsSettings() {
        launchAtLoginService.openSystemSettings()
    }

    // MARK: 显隐快捷键

    /// 改键的唯一入口：先纯校验（`HotKeyShortcutValidation`），再真实注册，
    /// **注册成功才落盘**——反过来会让存的键和实际生效的键分家。
    /// `nil` = 恢复默认 ⌥⇧⌘D。注册失败时 `GlobalHotKeyMonitor.update` 已自行回退旧键，
    /// 这里不用善后，只把失败报给界面。
    func applyEdgeToggleShortcut(_ stored: StoredHotKeyShortcut?) -> Result<Void, HotKeyChangeError> {
        let target: GlobalHotKeyShortcut
        if let stored {
            if let rejection = HotKeyShortcutValidation.validate(
                keyCode: stored.keyCode,
                carbonModifiers: stored.carbonModifiers
            ) {
                return .failure(.rejected(rejection))
            }
            target = GlobalHotKeyShortcut(stored: stored)
        } else {
            target = .edgeAutoHideMode
        }
        guard hotKeyRegistrar(target) == .registered else {
            return .failure(.registrationFailed)
        }
        store.setEdgeToggleShortcut(stored)
        return .success(())
    }

    // MARK: 系统 Dock

    func shouldPromptNativeDockRestoreOnQuit() async -> Bool {
        let canWrite = nativeDockPreferencesService.isAvailable
        let suppressPrompt = store.suppressQuitRestorePrompt
        let state = canWrite && !suppressPrompt ? await nativeDockPreferencesService.currentAutohideState() : nil
        return AutoHideToggleMenuModel.shouldPromptNativeDockRestoreOnQuit(
            canWriteDockPreferences: canWrite,
            suppressPrompt: suppressPrompt,
            dockState: state
        )
    }

    /// 只改本地镜像让 UI 对齐系统真值，**绝不反向应用**——展示一次设置界面
    /// 不该招来一次 `killall Dock`。写入期间不发起竞争读取；迟到的旧读取由代次丢弃。
    /// 返回 false 表示本次结果未被接受，调用方不得据此刷新在屏 UI。
    @discardableResult
    func reconcileNativeDockMirror() async -> Bool {
        guard !nativeDockWriteInFlight else { return false }
        nativeDockRefreshGeneration &+= 1
        let generation = nativeDockRefreshGeneration
        let state = await nativeDockPreferencesService.currentAutohideState()
        guard !Task.isCancelled,
              !nativeDockWriteInFlight,
              generation == nativeDockRefreshGeneration else { return false }
        _ = reconcileNativeDockMirror(using: state)
        return true
    }

    @discardableResult
    private func reconcileNativeDockMirror(using state: NativeDockAutohideState?) -> Double {
        guard let state else {
            // 读不到系统真值（沙箱等）时保持镜像不动，调用方按当前镜像继续。
            return store.nativeDockAutoHideDelay
        }
        if let target = AutoHideToggleMenuModel.reconciledStoreDelay(
            systemEnabled: state.enabled,
            systemDelay: state.delay,
            currentStoreDelay: store.nativeDockAutoHideDelay
        ) {
            store.setNativeDockAutoHideDelay(target)
        }
        return store.nativeDockAutoHideDelay
    }

    func applyNativeDock(target: Double) async -> NativeDockApplyOutcome {
        await applyNativeDock(recommendations: NativeDockRecommendations(
            autoHideDelay: target,
            minimizeEffectScale: false,
            minimizeIntoAppIcon: false,
            disableAttentionBounce: false
        ))
    }

    /// 引导那一屏的批量写入。**四象限回读只对 `autohide` 那一半负责**：只勾了 autohide 以外几项时
    /// 一次系统状态都不读、镜像一个字不动——没动 autohide 就没有「写完之后它变成什么」可解析。
    func applyNativeDock(recommendations: NativeDockRecommendations) async -> NativeDockApplyOutcome {
        await writeNativeDock(autohideTarget: recommendations.autoHideDelay) {
            try nativeDockPreferencesService.apply(recommendations: recommendations)
        }
    }

    func restoreNativeDockAutohide() async -> NativeDockApplyOutcome {
        await writeNativeDock(autohideTarget: AppSettingsStore.neverHideDelay) {
            try await nativeDockPreferencesService.restoreAutohideToSystemDefault()
        }
    }

    /// For autohide writes, reread the system state to derive `previous` instead of taking it
    /// from the UI: users can change it at any time with ⌥⌘D or in System Settings.
    /// Return errors without showing an alert; presentation belongs to the caller.
    private func writeNativeDock(
        autohideTarget: Double?,
        write: () async throws -> Void
    ) async -> NativeDockApplyOutcome {
        guard nativeDockPreferencesService.isAvailable else {
            return NativeDockApplyOutcome(
                resolvedDelay: store.nativeDockAutoHideDelay,
                error: NativeDockPreferencesError.sandboxed
            )
        }
        guard !nativeDockWriteInFlight else {
            return NativeDockApplyOutcome(
                resolvedDelay: store.nativeDockAutoHideDelay,
                error: NativeDockPreferencesError.writeInProgress
            )
        }

        nativeDockWriteInFlight = true
        nativeDockRefreshGeneration &+= 1
        defer { nativeDockWriteInFlight = false }

        var previous: Double?
        if autohideTarget != nil {
            let previousState = await nativeDockPreferencesService.currentAutohideState()
            previous = reconcileNativeDockMirror(using: previousState)
        }

        var writeError: Error?
        do {
            try await write()
        } catch {
            writeError = error
        }

        guard let target = autohideTarget, let previous else {
            return NativeDockApplyOutcome(resolvedDelay: store.nativeDockAutoHideDelay, error: writeError)
        }

        let readback = await nativeDockPreferencesService.currentAutohideState()
        let resolved = AutoHideToggleMenuModel.resolvedStoreDelay(
            writeSucceeded: writeError == nil,
            systemState: readback,
            target: target,
            previous: previous
        )
        store.setNativeDockAutoHideDelay(resolved)
        return NativeDockApplyOutcome(resolvedDelay: resolved, error: writeError)
    }

    func openNativeDockSettings() -> Bool {
        nativeDockPreferencesService.openSystemSettings()
    }

    // MARK: 检查更新

    /// 版本行同时给菜单和设置窗口用。发布后主线不 bump 版本号，光看数字分不出开发构建和
    /// 用户装的包，所以把来源一并显示出来（判定在纯 `BuildProvenance` 里，有单测）。
    var versionTitle: String? {
        let info = Bundle.main.infoDictionary
        #if DEBUG
        let isDebugBuild = true
        #else
        let isDebugBuild = false
        #endif
        return BuildProvenance.versionTitle(
            version: info?["CFBundleShortVersionString"] as? String,
            build: info?["CFBundleVersion"] as? String,
            isDebugBuild: isDebugBuild,
            bundlePath: Bundle.main.bundleURL.path
        )
    }

    /// 用户主动检查更新。**结果界面完全由 Sparkle 自己出**（有新版 / 已是最新 / 查不到），
    /// 所以这里既不返回文案也不需要 alert——原来那份 `UpdateCheckAlertContent` 连同
    /// 「去官网手动下载」的措辞一起删掉了，因为现在真的不用手动下载了。
    func checkForUpdates() {
        updateService.checkForUpdates()
    }

    /// 两套界面的「检查更新」按钮共用的可用态。
    var canCheckForUpdates: Bool {
        updateService.canCheckForUpdates
    }

    /// 定时检查发现的、还等着用户处理的版本号。状态栏据此点亮图标上的小圆点，
    /// 并把「检查更新…」那行换成「安装 X.Y.Z…」。
    var pendingUpdateVersion: String? {
        updateService.pendingUpdateVersion
    }

    var isPendingUpdateReadyToInstall: Bool {
        updateService.isPendingUpdateReadyToInstall
    }

    /// The 「自动下载并安装更新」 checkbox; same no-mirror rule as `automaticallyChecksForUpdates`.
    var automaticallyDownloadsUpdates: Bool {
        get { updateService.automaticallyDownloadsUpdates }
        set {
            objectWillChange.send()
            updateService.automaticallyDownloadsUpdates = newValue
        }
    }

    /// 设置窗口那个「自动检查更新」勾选项。
    ///
    /// 真值存在 Sparkle 那边，**不在 `AppSettingsStore` 里另存镜像**：两份状态必然漂，
    /// 而且 Sparkle 自己也会写这个偏好。
    var automaticallyChecksForUpdates: Bool {
        get { updateService.automaticallyChecksForUpdates }
        set {
            // A pass-through computed property publishes nothing on its own: without this the
            // checkbox keeps its old look while the real value has already flipped.
            objectWillChange.send()
            updateService.automaticallyChecksForUpdates = newValue
        }
    }

    // MARK: 应用内反馈

    /// 返回 false = 已经有一次提交在飞，本次忽略。
    func beginFeedback() -> Bool {
        feedbackState.begin()
    }

    func finishFeedback() {
        feedbackState.finish()
    }

    /// Never throws: the pane always gets copy. Any attachment failure rejects the whole submission so
    /// the draft survives for a retry. Failure copy follows the real cause (`FeedbackFailure`) — a blanket
    /// "check your network" sends users the wrong way on rate limits and a full attachment quota.
    func performFeedback(
        message: String,
        contact: String,
        diagnostics: String? = nil,
        attachments: [FeedbackAttachment] = []
    ) async -> FeedbackAlertContent {
        if let rejection = FeedbackDraftCheck.validate(message: message, contact: contact) {
            return FeedbackAlertContent(rejection: rejection)
        }
        let trimmedContact = contact.trimmingCharacters(in: .whitespacesAndNewlines)
        let draft = FeedbackDraft(
            message: message.trimmingCharacters(in: .whitespacesAndNewlines),
            contact: trimmedContact.isEmpty ? nil : trimmedContact,
            // 版本行带构建来源后缀（开发版 / 非安装位置），排查问题时正需要它。
            appVersion: versionTitle,
            macosVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            lang: Bundle.main.preferredLocalizations.first ?? "en",
            diagnostics: diagnostics,
            attachments: attachments
        )
        do {
            try await feedbackSubmitter.submit(draft)
            return .sent
        } catch {
            return FeedbackAlertContent(failure: FeedbackFailure(error: error))
        }
    }

    // MARK: 邮箱订阅

    /// 返回 false = 已经有一次提交在飞，本次忽略。
    func beginSubscription() -> Bool {
        subscriptionState.begin()
    }

    func finishSubscription() {
        subscriptionState.finish()
    }

    /// 把 throws 吞成「一定有文案」，界面层不处理 error——和 `performUpdateCheck` 同一约定。
    ///
    /// 首装日期从 `InstallationRecord` 现取：它是「原始用户」的主凭据，随邮箱一起送上去，
    /// 将来兑现承诺时才能按安装时间筛人，而不是只能看订阅时间。
    /// ⚠️ 上报这个日期的事**必须**写在设置界面上，不能悄悄发。
    func performSubscription(email: String) async -> SubscriptionAlertContent {
        do {
            let outcome = try await subscriptionSubmitter.submit(
                email: email,
                firstLaunchDate: InstallationRecord.firstLaunchDate()
            )
            let content = SubscriptionAlertContent(outcome: outcome)
            if content.didSubscribe {
                store.setHasSubscribed(true)
            }
            return content
        } catch SubscriptionError.invalidEmail {
            return .invalidEmail
        } catch {
            return .failure
        }
    }
}
