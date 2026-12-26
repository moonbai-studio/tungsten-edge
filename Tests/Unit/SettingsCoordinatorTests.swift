import Carbon.HIToolbox
import Combine
import SwiftUI
import XCTest

@MainActor
final class SettingsCoordinatorTests: XCTestCase {
    private struct WidthProbe: View {
        @ObservedObject var store: AppSettingsStore
        var body: some View {
            FixedWindowTitle(title: String(repeating: "window title ", count: 20), color: .primary,
                             scale: 1, sizing: store.chipLabelSizing, chipID: "input-probe")
        }
    }

    func testAllFiveWidthInputsCommitMeasuredFinalGeometryBeforeReturning() {
        let store = makeStore()
        store.setWindowLabelMode(.fixedWidth)
        let coordinator = makeCoordinator(store: store)
        let session = TaskbarLayoutSession()
        let presentation = PanelHeightResizePresentation()
        let panel = NonConstrainingPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100),
                                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let content = NSHostingView(rootView: WidthProbe(store: store)
            .modifier(PanelHeightResizeModifier(presentation: presentation)))
        let host = ManualPanelHost(contentView: content, in: panel)
        defer { panel.close() }
        host.layoutContent()
        session.prepare = { presentation.kind = $0; host.layoutContent() }
        session.commit = {
            host.layoutContent()
            XCTAssertEqual(host.fittingSize.width, FixedLabelLayout(store.windowLabelWidth).card)
        }
        session.release = { _ in presentation.kind = nil }
        store.layoutChangeHandler = { session.change($0, mutation: $1) }
        coordinator.layoutSessionBeginHandler = { session.begin($0) }
        coordinator.layoutSessionEndHandler = { session.end(token: $0) }
        coordinator.layoutSessionAcceptsHandler = { session.accepts($0, kind: $1) }

        let token = coordinator.beginWindowLabelWidthEditing()
        for width: CGFloat in [30, 100, 150] {
            coordinator.setWindowLabelWidth(WindowLabelWidth(clamping: width), token: token)
            XCTAssertEqual(host.fittingSize.width, width + 56)
        }
        coordinator.endWindowLabelWidthEditing(token: token)

        let slider = WindowLabelWidthSliderView()
        slider.change = { coordinator.setWindowLabelWidth($0, token: $1) }
        slider.doubleValue = 186
        XCTAssertTrue(slider.sendAction(slider.action, to: slider.target))
        XCTAssertEqual(host.fittingSize.width, 186)

        let left = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{f702}", charactersIgnoringModifiers: "\u{f702}",
            isARepeat: false, keyCode: 123)!
        let right = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{f703}", charactersIgnoringModifiers: "\u{f703}",
            isARepeat: false, keyCode: 124)!
        slider.keyDown(with: left)
        XCTAssertEqual(store.windowLabelWidth.points, 129)
        XCTAssertEqual(host.fittingSize.width, 185)

        slider.sync(width: FixedLabelLayout.width(forCard: 41))
        slider.keyDown(with: left)
        XCTAssertEqual(store.windowLabelWidth, .iconOnly)
        XCTAssertEqual(store.windowLabelMode, .fixedWidth)
        XCTAssertTrue(store.usesIconOnlyWindowLabels)
        slider.keyDown(with: right)
        XCTAssertEqual(FixedLabelLayout(store.windowLabelWidth).card, 41)
        XCTAssertFalse(store.usesIconOnlyWindowLabels)

        coordinator.setWindowLabelMode(.fixedWidth)
        XCTAssertTrue(store.fixedWindowLabelWidth)
        XCTAssertEqual(host.fittingSize.width, 41)
        coordinator.setWindowLabelWidth(.default)
        XCTAssertEqual(host.fittingSize.width, 131)
        XCTAssertTrue(store.fixedWindowLabelWidth)
        XCTAssertNil(session.active)
    }

    func testAutomaticMaxWidthInputsCommitMeasuredGeometryAndKeepShortTitlesNatural() {
        let store = makeStore()
        XCTAssertEqual(store.windowLabelMode, .automatic)
        let coordinator = makeCoordinator(store: store)
        let session = TaskbarLayoutSession()
        let presentation = PanelHeightResizePresentation()
        let panel = NonConstrainingPanel(contentRect: NSRect(x: 0, y: 0, width: 500, height: 100),
                                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let shortTitle = "访达"
        let longTitle = String(repeating: "window title ", count: 25)
        struct AutomaticProbe: View {
            @ObservedObject var store: AppSettingsStore
            let shortTitle: String
            let longTitle: String
            var body: some View {
                HStack(spacing: 0) {
                    WindowChipTitleLabel(title: shortTitle, color: .primary, scale: 1,
                                         sizing: store.chipLabelSizing, chipID: "short-probe")
                    WindowChipTitleLabel(title: longTitle, color: .primary, scale: 1,
                                         sizing: store.chipLabelSizing, chipID: "long-probe")
                }
            }
        }
        let content = NSHostingView(rootView: AutomaticProbe(store: store, shortTitle: shortTitle, longTitle: longTitle)
            .modifier(PanelHeightResizeModifier(presentation: presentation)))
        let host = ManualPanelHost(contentView: content, in: panel)
        defer { panel.close() }
        let shortExpected = ChipPillMetrics.labelWidth(title: shortTitle, scale: 1, sizing: .default)
        host.layoutContent()
        session.prepare = { presentation.kind = $0; host.layoutContent() }
        session.commit = {
            host.layoutContent()
            let expected = shortExpected + ceil(store.automaticWindowLabelWidth.points)
            XCTAssertEqual(host.fittingSize.width, expected, accuracy: 0.5)
        }
        session.release = { _ in presentation.kind = nil }
        store.layoutChangeHandler = { session.change($0, mutation: $1) }
        coordinator.layoutSessionBeginHandler = { session.begin($0) }
        coordinator.layoutSessionEndHandler = { session.end(token: $0) }
        coordinator.layoutSessionAcceptsHandler = { session.accepts($0, kind: $1) }

        let token = coordinator.beginWindowLabelWidthEditing()
        for ceiling: CGFloat in [60, 140, 220] {
            coordinator.setAutomaticWindowLabelWidth(AutomaticWindowLabelWidth(clamping: ceiling), token: token)
            XCTAssertEqual(host.fittingSize.width, shortExpected + ceiling, accuracy: 0.5)
        }
        coordinator.endWindowLabelWidthEditing(token: token)

        let slider = WindowLabelWidthSliderView()
        slider.change = { coordinator.setWindowLabelWidth($0, token: $1) }
        slider.automaticChange = { coordinator.setAutomaticWindowLabelWidth($0, token: $1) }
        slider.sync(mode: .automatic(store.automaticWindowLabelWidth))
        XCTAssertEqual(slider.minValue, Double(AutomaticWindowLabelWidth.minimum))
        XCTAssertEqual(slider.maxValue, Double(AutomaticWindowLabelWidth.maximum))
        XCTAssertEqual(slider.doubleValue, 220)

        slider.doubleValue = 185
        XCTAssertTrue(slider.sendAction(slider.action, to: slider.target))
        XCTAssertEqual(store.automaticWindowLabelWidth.points, 185)
        XCTAssertEqual(store.windowLabelWidth, .default)

        let left = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{f702}", charactersIgnoringModifiers: "\u{f702}",
            isARepeat: false, keyCode: 123)!
        let right = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{f703}", charactersIgnoringModifiers: "\u{f703}",
            isARepeat: false, keyCode: 124)!
        slider.keyDown(with: left)
        XCTAssertEqual(store.automaticWindowLabelWidth.points, 184)
        slider.keyDown(with: right)
        XCTAssertEqual(store.automaticWindowLabelWidth.points, 185)

        // Switching the same slider instance to fixed mode updates bounds and routes only to fixed width.
        slider.sync(mode: .fixed(store.windowLabelWidth))
        XCTAssertEqual(slider.minValue, Double(FixedLabelLayout.minimum))
        XCTAssertEqual(slider.maxValue, Double(FixedLabelLayout.maximum))
        slider.doubleValue = 110
        XCTAssertTrue(slider.sendAction(slider.action, to: slider.target))
        XCTAssertEqual(store.automaticWindowLabelWidth.points, 185)
        XCTAssertEqual(FixedLabelLayout(store.windowLabelWidth).card, 110, accuracy: 0.001)

        // Reset automatic width leaves fixed width intact.
        coordinator.setAutomaticWindowLabelWidth(.default)
        XCTAssertEqual(store.automaticWindowLabelWidth, .default)
        XCTAssertEqual(FixedLabelLayout(store.windowLabelWidth).card, 110, accuracy: 0.001)
        XCTAssertNil(session.active)
    }

    func testCancelledWidthAndHeightCallbacksCannotMutateSuccessorSessions() {
        let store = makeStore()
        let coordinator = makeCoordinator(store: store)
        let session = TaskbarLayoutSession()
        coordinator.layoutSessionBeginHandler = { session.begin($0) }
        coordinator.layoutSessionEndHandler = { session.end(token: $0) }
        coordinator.layoutSessionAcceptsHandler = { session.accepts($0, kind: $1) }
        let widthToken = coordinator.beginWindowLabelWidthEditing()
        let heightToken = coordinator.beginTaskbarHeightEditing()
        coordinator.setWindowLabelWidth(WindowLabelWidth(clamping: 240), token: widthToken)
        coordinator.endWindowLabelWidthEditing(token: widthToken)
        XCTAssertEqual(store.windowLabelWidth, .default)
        XCTAssertEqual(session.active?.token, heightToken)
        let nextWidthToken = coordinator.beginWindowLabelWidthEditing()
        coordinator.setTaskbarHeight(DockPanelHeight(clamping: 120), token: heightToken)
        coordinator.endTaskbarHeightEditing(token: heightToken)
        XCTAssertEqual(store.dockPanelHeight, .default)
        XCTAssertEqual(session.active?.token, nextWidthToken)
        coordinator.endLayoutEditing()
        coordinator.setWindowLabelWidth(WindowLabelWidth(clamping: 40), token: nextWidthToken)
        XCTAssertEqual(store.windowLabelWidth, .default)
        XCTAssertNil(session.active)
    }

    func testTaskbarHeightCommitReadsTheNewHeightBeforeTheSetterReturns() {
        let store = makeStore()
        let coordinator = makeCoordinator(store: store)
        var committed: [DockPanelHeight] = []
        store.layoutChangeHandler = { _, mutation in mutation(); committed.append(store.dockPanelHeight) }

        let heights = [63, 32, 120, 54].map { DockPanelHeight(clamping: CGFloat($0)) }
        for (index, height) in heights.enumerated() {
            coordinator.setTaskbarHeight(height)
            XCTAssertEqual(store.dockPanelHeight, height)
            XCTAssertEqual(committed, Array(heights.prefix(index + 1)))
        }
    }

    func testUnchangedTaskbarHeightDoesNotCommitAgain() {
        let store = makeStore()
        let coordinator = makeCoordinator(store: store)
        var commits = 0
        store.layoutChangeHandler = { _, mutation in mutation(); commits += 1 }

        coordinator.setTaskbarHeight(store.dockPanelHeight)
        XCTAssertEqual(commits, 0)
        coordinator.setTaskbarHeight(DockPanelHeight(clamping: 80))
        coordinator.setTaskbarHeight(DockPanelHeight(clamping: 80))
        XCTAssertEqual(commits, 1)
    }

    func testTaskbarHeightStillUpdatesWithoutARunningTaskbar() {
        let store = makeStore()
        let coordinator = makeCoordinator(store: store)
        let height = DockPanelHeight(clamping: 63)

        coordinator.setTaskbarHeight(height)

        XCTAssertEqual(store.dockPanelHeight, height)
    }

    func testLaunchStateStartsFromCacheThenRefreshesFromService() async {
        let store = makeStore(launchAtLogin: true)
        let launch = LaunchServiceStub(state: .off)
        let coordinator = makeCoordinator(store: store, launch: launch)

        XCTAssertEqual(coordinator.launchAtLoginState, .on)
        let firstRefreshAccepted = await coordinator.refreshLaunchAtLoginState()
        XCTAssertTrue(firstRefreshAccepted)
        XCTAssertEqual(coordinator.launchAtLoginState, .off)

        launch.state = .requiresApproval
        let secondRefreshAccepted = await coordinator.refreshLaunchAtLoginState()
        XCTAssertTrue(secondRefreshAccepted)
        XCTAssertEqual(coordinator.launchAtLoginState, .requiresApproval)
    }

    func testLaunchFailureDoesNotChangeStoredMirror() {
        let store = makeStore(launchAtLogin: false)
        let launch = LaunchServiceStub(state: .off)
        launch.setError = TestError.failed
        let coordinator = makeCoordinator(store: store, launch: launch)

        guard case .failure = coordinator.setLaunchAtLogin(true) else {
            return XCTFail("expected failure")
        }
        XCTAssertFalse(store.launchAtLogin)
        XCTAssertEqual(coordinator.launchAtLoginState, .off)
    }

    func testLaunchSuccessUpdatesMirrorAndPublishedState() {
        let store = makeStore(launchAtLogin: false)
        let launch = LaunchServiceStub(state: .off)
        launch.stateAfterSet = .on
        let coordinator = makeCoordinator(store: store, launch: launch)

        guard case .success = coordinator.setLaunchAtLogin(true) else {
            return XCTFail("expected success")
        }
        XCTAssertTrue(store.launchAtLogin)
        XCTAssertEqual(coordinator.launchAtLoginState, .on)
    }

    func testNativeApplyReadsLivePreviousAndPublishesReadback() async {
        let store = makeStore(nativeDelay: AppSettingsStore.neverHideDelay)
        let native = NativeDockServiceStub(states: [
            NativeDockAutohideState(enabled: true, delay: 0.4),
            NativeDockAutohideState(enabled: true, delay: 0.7),
        ])
        let coordinator = makeCoordinator(store: store, native: native)

        let outcome = await coordinator.applyNativeDock(target: 1.0)

        XCTAssertEqual(native.appliedDelays, [1.0])
        XCTAssertEqual(outcome.resolvedDelay, 0.7)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(store.nativeDockAutoHideDelay, 0.7)
    }

    func testNativeApplyFallsBackToMirrorWhenBothReadsFail() async {
        let store = makeStore(nativeDelay: 0.3)
        let native = NativeDockServiceStub(states: [nil, nil])
        let coordinator = makeCoordinator(store: store, native: native)

        let outcome = await coordinator.applyNativeDock(target: 1.0)

        XCTAssertEqual(outcome.resolvedDelay, 1.0)
        XCTAssertEqual(store.nativeDockAutoHideDelay, 1.0)
    }

    func testNativeFailureAndUnreadableReadbackKeepsLivePrevious() async {
        let store = makeStore(nativeDelay: 0.2)
        let native = NativeDockServiceStub(states: [
            NativeDockAutohideState(enabled: true, delay: 0.6),
            nil,
        ])
        native.applyError = TestError.failed
        let coordinator = makeCoordinator(store: store, native: native)

        let outcome = await coordinator.applyNativeDock(target: 1.0)

        XCTAssertNotNil(outcome.error)
        XCTAssertEqual(outcome.resolvedDelay, 0.6)
        XCTAssertEqual(store.nativeDockAutoHideDelay, 0.6)
    }

    func testNativeFailureStillUsesReadablePartialResult() async {
        let store = makeStore(nativeDelay: 0.2)
        let native = NativeDockServiceStub(states: [
            NativeDockAutohideState(enabled: true, delay: 0.6),
            NativeDockAutohideState(enabled: true, delay: 0.8),
        ])
        native.applyError = TestError.failed
        let coordinator = makeCoordinator(store: store, native: native)

        let outcome = await coordinator.applyNativeDock(target: 1.0)

        XCTAssertNotNil(outcome.error)
        XCTAssertEqual(outcome.resolvedDelay, 0.8)
        XCTAssertEqual(store.nativeDockAutoHideDelay, 0.8)
    }

    /// 只勾了最小化那两条时：一次系统状态都不该读，镜像一个字不该动。
    /// 读了就意味着「写完 autohide 之后它变成什么」，可这一轮根本没碰 autohide。
    func testMinimizeOnlyRecommendationsSkipReadbackAndLeaveMirrorAlone() async {
        let store = makeStore(nativeDelay: 0.3)
        let native = NativeDockServiceStub(states: [
            NativeDockAutohideState(enabled: true, delay: 0.9),
            NativeDockAutohideState(enabled: true, delay: 0.9),
        ])
        let coordinator = makeCoordinator(store: store, native: native)

        let recommendations = WelcomeGuideSelection(
            hidesDock: false,
            usesScaleMinimizeEffect: true,
            minimizesIntoAppIcon: true,
            stopsAttentionBounce: false
        ).recommendations(hideDelay: AppSettingsStore.neverWakeDelay)
        let outcome = await coordinator.applyNativeDock(recommendations: recommendations)

        XCTAssertEqual(native.appliedRecommendations, [recommendations])
        XCTAssertTrue(native.appliedDelays.isEmpty)
        XCTAssertEqual(native.states.count, 2, "一条系统状态都不该被消费")
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.resolvedDelay, 0.3)
        XCTAssertEqual(store.nativeDockAutoHideDelay, 0.3)
    }

    /// 三条全勾：最小化两项一起写，autohide 那一半仍走四象限回读。
    func testFullRecommendationsWriteEverythingAndStillResolveMirror() async {
        let store = makeStore(nativeDelay: AppSettingsStore.neverHideDelay)
        let native = NativeDockServiceStub(states: [
            NativeDockAutohideState(enabled: false, delay: nil),
            NativeDockAutohideState(enabled: true, delay: 999.0),
        ])
        let coordinator = makeCoordinator(store: store, native: native)

        let recommendations = WelcomeGuideSelection.recommended
            .recommendations(hideDelay: AppSettingsStore.neverWakeDelay)
        let outcome = await coordinator.applyNativeDock(recommendations: recommendations)

        XCTAssertEqual(native.appliedRecommendations, [recommendations])
        XCTAssertEqual(recommendations.autoHideDelay, AppSettingsStore.neverWakeDelay)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.resolvedDelay, AppSettingsStore.neverWakeDelay)
        XCTAssertEqual(store.nativeDockAutoHideDelay, AppSettingsStore.neverWakeDelay)
    }

    func testSandboxUnavailableDoesNotWriteOrChangeMirror() async {
        let store = makeStore(nativeDelay: 0.5)
        let native = NativeDockServiceStub(isAvailable: false)
        let coordinator = makeCoordinator(store: store, native: native)

        let outcome = await coordinator.applyNativeDock(target: 1.0)

        XCTAssertNotNil(outcome.error)
        XCTAssertEqual(outcome.resolvedDelay, 0.5)
        XCTAssertTrue(native.appliedDelays.isEmpty)
        XCTAssertEqual(store.nativeDockAutoHideDelay, 0.5)
    }

    func testQuitRestorePromptUsesLiveDockStateAndSkipsReadWhenSuppressed() async {
        let store = makeStore(nativeDelay: AppSettingsStore.neverHideDelay)
        let native = NativeDockServiceStub(states: [
            .init(enabled: true, delay: 999),
            .init(enabled: false, delay: 999),
            .init(enabled: true, delay: 999),
        ])
        let coordinator = makeCoordinator(store: store, native: native)

        let initiallyPrompts = await coordinator.shouldPromptNativeDockRestoreOnQuit()
        let promptsAfterDockShown = await coordinator.shouldPromptNativeDockRestoreOnQuit()
        store.setSuppressQuitRestorePrompt(true)
        let promptsAfterOptOut = await coordinator.shouldPromptNativeDockRestoreOnQuit()

        XCTAssertTrue(initiallyPrompts)
        XCTAssertFalse(promptsAfterDockShown)
        XCTAssertFalse(promptsAfterOptOut)
        XCTAssertEqual(native.states.count, 1)
    }

    func testMenuQuitWithoutPromptSchedulesTerminationAndKeepsGuardUntilRefused() async {
        let store = makeStore()
        let native = NativeDockServiceStub(states: [.init(enabled: false, delay: nil)])
        var scheduled = 0
        var didReturn: (@MainActor () -> Void)?
        let menu = makeQuitMenu(store: store, native: native, onQuit: {
            scheduled += 1
            didReturn = $0
        }, prompt: {
            XCTFail("Visible Dock must not prompt")
            return .cancel
        })

        await menu.quitFromMenu()
        XCTAssertEqual(scheduled, 1)
        XCTAssertTrue(menu.quitInFlight)
        await menu.quitFromMenu()
        XCTAssertEqual(scheduled, 1)
        XCTAssertNotNil(didReturn)
        didReturn?()
        XCTAssertFalse(menu.quitInFlight)
        await menu.quitFromMenu()
        XCTAssertEqual(scheduled, 2)
        XCTAssertTrue(menu.quitInFlight)
    }

    func testMenuQuitRestoresBeforeSchedulingTermination() async {
        let store = makeStore()
        let native = NativeDockServiceStub(states: [.init(enabled: true, delay: 999)])
        var scheduled = 0
        let menu = makeQuitMenu(store: store, native: native, onQuit: { _ in
            XCTAssertEqual(native.restoreCount, 1)
            scheduled += 1
        }, prompt: { .restore })

        await menu.quitFromMenu()

        XCTAssertEqual(scheduled, 1)
        XCTAssertTrue(menu.quitInFlight)
        XCTAssertFalse(store.suppressQuitRestorePrompt)
    }

    func testMenuQuitWithoutRestoringPersistsSuppressionOnlyWhenChecked() async {
        for suppress in [false, true] {
            let store = makeStore()
            let native = NativeDockServiceStub(states: [.init(enabled: true, delay: 999)])
            var scheduled = 0
            let menu = makeQuitMenu(store: store, native: native, onQuit: { _ in
                scheduled += 1
            }, prompt: { .quitWithoutRestoring(suppressPrompt: suppress) })

            await menu.quitFromMenu()

            XCTAssertEqual(scheduled, 1)
            XCTAssertEqual(native.restoreCount, 0)
            XCTAssertTrue(menu.quitInFlight)
            XCTAssertEqual(store.suppressQuitRestorePrompt, suppress)
        }
    }

    func testMenuQuitCancelResetsGuardAndAllowsRetry() async {
        let store = makeStore()
        let native = NativeDockServiceStub(states: [
            .init(enabled: true, delay: 999), .init(enabled: true, delay: 999),
        ])
        var prompts = 0
        let menu = makeQuitMenu(store: store, native: native, onQuit: { _ in
            XCTFail("Cancel must not schedule termination")
        }, prompt: {
            prompts += 1
            return .cancel
        })

        await menu.quitFromMenu()
        XCTAssertFalse(menu.quitInFlight)
        await menu.quitFromMenu()
        XCTAssertFalse(menu.quitInFlight)
        XCTAssertEqual(prompts, 2)
        XCTAssertEqual(native.restoreCount, 0)
        XCTAssertFalse(store.suppressQuitRestorePrompt)
    }

    func testMenuQuitRefusalResetsGuardOnBothPromptedExitBranches() async {
        for choice: StatusMenuController.QuitChoice in [.restore, .quitWithoutRestoring(suppressPrompt: false)] {
            let store = makeStore()
            let native = NativeDockServiceStub(states: [.init(enabled: true, delay: 999)])
            var didReturn: (@MainActor () -> Void)?
            let menu = makeQuitMenu(store: store, native: native, onQuit: { didReturn = $0 }, prompt: { choice })

            await menu.quitFromMenu()
            XCTAssertTrue(menu.quitInFlight)
            XCTAssertNotNil(didReturn)
            didReturn?()
            XCTAssertFalse(menu.quitInFlight)
        }
    }

    func testMenuQuitRestoreFailureShowsErrorAndPromptsAgainBeforeCancelling() async {
        let store = makeStore()
        let native = NativeDockServiceStub(states: [.init(enabled: true, delay: 999)])
        native.applyError = TestError.failed
        var prompts = 0
        var errors = 0
        let menu = makeQuitMenu(store: store, native: native, onQuit: { _ in
            XCTFail("Failed restore must not schedule termination")
        }, prompt: {
            prompts += 1
            return prompts == 1 ? .restore : .cancel
        }, showError: { _, _ in errors += 1 })

        await menu.quitFromMenu()

        XCTAssertEqual(prompts, 2)
        XCTAssertEqual(errors, 1)
        XCTAssertEqual(native.restoreCount, 1)
        XCTAssertFalse(menu.quitInFlight)
    }

    private func makeQuitMenu(
        store: AppSettingsStore,
        native: NativeDockPreferencesServicing,
        onQuit: @escaping StatusMenuController.TerminationScheduler,
        prompt: @escaping @MainActor () async -> StatusMenuController.QuitChoice,
        showError: @escaping @MainActor (String, String) async -> Void = { _, _ in XCTFail("Unexpected alert") }
    ) -> StatusMenuController {
        StatusMenuController(
            store: store,
            menuBarIconStore: MenuBarIconStore(
                defaults: UserDefaults(suiteName: UUID().uuidString)!,
                file: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                queue: .global(qos: .utility)
            ),
            settingsCoordinator: makeCoordinator(store: store, native: native),
            isAccessibilityTrusted: { true },
            onShowDebugConsole: {},
            onExportDebugSnapshot: {},
            onShowSettings: {},
            onQuit: onQuit,
            hotKeyGlyphs: { "" },
            promptQuit: prompt,
            showError: showError
        )
    }

    func testNativeDockRestoreRejectsSandboxWithoutReadingOrWriting() async {
        let store = makeStore(nativeDelay: 0.6)
        let native = NativeDockServiceStub(isAvailable: false, states: [.init(enabled: true, delay: 999)])
        let coordinator = makeCoordinator(store: store, native: native)

        let outcome = await coordinator.restoreNativeDockAutohide()

        guard case .sandboxed? = outcome.error as? NativeDockPreferencesError else {
            return XCTFail("Expected a sandbox error")
        }
        XCTAssertEqual(native.restoreCount, 0)
        XCTAssertEqual(native.states.count, 1)
        XCTAssertEqual(outcome.resolvedDelay, 0.6)
        XCTAssertEqual(store.nativeDockAutoHideDelay, 0.6)
    }

    func testNativeDockRestoreUpdatesMirrorFromReadbackOrSuccessfulTarget() async {
        for (readback, expected) in [
            (NativeDockAutohideState(enabled: false, delay: nil), AppSettingsStore.neverHideDelay),
            (NativeDockAutohideState(enabled: true, delay: 0.7), 0.7),
            (nil, AppSettingsStore.neverHideDelay),
        ] {
            let store = makeStore(nativeDelay: 0.5)
            let native = NativeDockServiceStub(states: [.init(enabled: true, delay: 999), readback])
            let coordinator = makeCoordinator(store: store, native: native)

            let outcome = await coordinator.restoreNativeDockAutohide()

            XCTAssertNil(outcome.error)
            XCTAssertEqual(native.restoreCount, 1)
            XCTAssertTrue(native.appliedRecommendations.isEmpty)
            XCTAssertTrue(native.states.isEmpty)
            XCTAssertEqual(outcome.resolvedDelay, expected)
            XCTAssertEqual(store.nativeDockAutoHideDelay, expected)
        }
    }

    func testNativeDockRestoreReturnsFailureAndUsesReadbackOrLivePrevious() async {
        for (readback, expected) in [(NativeDockAutohideState(enabled: false, delay: 999), -1.0), (nil, 999.0)] {
            let store = makeStore(nativeDelay: 0.5)
            let native = NativeDockServiceStub(states: [.init(enabled: true, delay: 999), readback])
            native.applyError = TestError.failed
            let coordinator = makeCoordinator(store: store, native: native)

            let outcome = await coordinator.restoreNativeDockAutohide()

            XCTAssertEqual(outcome.error as? TestError, .failed)
            XCTAssertEqual(native.restoreCount, 1)
            XCTAssertEqual(outcome.resolvedDelay, expected)
            XCTAssertEqual(store.nativeDockAutoHideDelay, expected)
        }
    }

    func testOlderLaunchRefreshCannotOverwriteNewerResult() async {
        let reader = ControlledLaunchStateReader()
        let launch = ControlledLaunchService(reader: reader)
        let coordinator = SettingsCoordinator(
            store: makeStore(),
            launchAtLoginService: launch,
            nativeDockPreferencesService: NativeDockServiceStub(),
            updateService: UpdateControlStub(),
            subscriptionSubmitter: SubscriptionSubmitterStub(),
            feedbackSubmitter: FeedbackSubmitterStub(),
            hotKeyRegistrar: { _ in .registered }
        )

        let older = Task { await coordinator.refreshLaunchAtLoginState() }
        await reader.waitForReadCount(1)
        let newer = Task { await coordinator.refreshLaunchAtLoginState() }
        await reader.waitForReadCount(2)

        await reader.resume(id: 1, state: .on)
        let newerAccepted = await newer.value
        XCTAssertTrue(newerAccepted)
        await reader.resume(id: 0, state: .off)
        let olderAccepted = await older.value
        XCTAssertFalse(olderAccepted)
        XCTAssertEqual(coordinator.launchAtLoginState, .on)
    }

    func testPrewarmReadCannotOverwriteNativeDockWrite() async {
        let reader = ControlledNativeDockStateReader()
        let native = ControlledNativeDockService(reader: reader)
        let store = makeStore(nativeDelay: 0.1)
        let coordinator = SettingsCoordinator(
            store: store,
            launchAtLoginService: LaunchServiceStub(state: .off),
            nativeDockPreferencesService: native,
            updateService: UpdateControlStub(),
            subscriptionSubmitter: SubscriptionSubmitterStub(),
            feedbackSubmitter: FeedbackSubmitterStub(),
            hotKeyRegistrar: { _ in .registered }
        )

        let prewarm = Task { await coordinator.reconcileNativeDockMirror() }
        await reader.waitForReadCount(1)
        let write = Task { await coordinator.applyNativeDock(target: 0.9) }
        await reader.waitForReadCount(2)

        await reader.resume(id: 0, state: NativeDockAutohideState(enabled: true, delay: 0.2))
        let prewarmAccepted = await prewarm.value
        XCTAssertFalse(prewarmAccepted)
        await reader.resume(id: 1, state: NativeDockAutohideState(enabled: true, delay: 0.3))
        await reader.waitForReadCount(3)
        await reader.resume(id: 2, state: NativeDockAutohideState(enabled: true, delay: 0.9))

        let outcome = await write.value
        XCTAssertEqual(native.appliedDelays, [0.9])
        XCTAssertEqual(outcome.resolvedDelay, 0.9)
        XCTAssertEqual(store.nativeDockAutoHideDelay, 0.9)
    }

    func testNativeDockRestoreSharesWriteLockAndInvalidatesOlderRefresh() async {
        let reader = ControlledNativeDockStateReader()
        let native = ControlledNativeDockService(reader: reader)
        let store = makeStore(nativeDelay: 0.5)
        let coordinator = makeCoordinator(store: store, native: native)

        let prewarm = Task { await coordinator.reconcileNativeDockMirror() }
        await reader.waitForReadCount(1)
        let restore = Task { await coordinator.restoreNativeDockAutohide() }
        await reader.waitForReadCount(2)

        let overlappingApply = await coordinator.applyNativeDock(recommendations: .init(
            autoHideDelay: nil,
            minimizeEffectScale: true,
            minimizeIntoAppIcon: false,
            disableAttentionBounce: false
        ))
        switch overlappingApply.error as? NativeDockPreferencesError {
        case .writeInProgress?: break
        default:
            XCTFail("Expected an in-flight error")
        }
        XCTAssertTrue(native.appliedRecommendations.isEmpty)
        await reader.resume(id: 1, state: .init(enabled: true, delay: 999))
        await reader.waitForReadCount(3)
        await reader.resume(id: 2, state: .init(enabled: false, delay: nil))
        let outcome = await restore.value
        XCTAssertNil(outcome.error)
        XCTAssertEqual(native.restoreCount, 1)

        await reader.resume(id: 0, state: .init(enabled: true, delay: 0.2))
        let prewarmAccepted = await prewarm.value
        XCTAssertFalse(prewarmAccepted)
        XCTAssertEqual(store.nativeDockAutoHideDelay, AppSettingsStore.neverHideDelay)
    }

    /// 两套界面共用同一个更新器：菜单和设置窗口各点一次「检查更新」，
    /// 到的是同一个对象，不会各发各的。
    ///
    /// 「正在检查时不能再点」这条守卫现在归 Sparkle（`canCheckForUpdates`），
    /// 不再由本对象维护，所以这里只验注入与透传。
    func testUpdateCheckGoesThroughTheSingleSharedUpdater() {
        let updates = UpdateControlStub()
        let coordinator = makeCoordinator(updates: updates)

        XCTAssertTrue(coordinator.canCheckForUpdates)
        coordinator.checkForUpdates()
        coordinator.checkForUpdates()
        XCTAssertEqual(updates.checkCount, 2)

        updates.canCheckForUpdates = false
        XCTAssertFalse(coordinator.canCheckForUpdates)
    }

    /// 「自动检查更新」的真值必须落在更新器上，**不许在本地存镜像**——
    /// 两份状态一定会漂，而且 Sparkle 自己也会写这个偏好。
    func testAutomaticUpdateTogglePassesStraightThroughToTheUpdater() {
        let updates = UpdateControlStub()
        let coordinator = makeCoordinator(updates: updates)

        coordinator.automaticallyChecksForUpdates = false
        XCTAssertFalse(updates.automaticallyChecksForUpdates)
        XCTAssertFalse(coordinator.automaticallyChecksForUpdates)

        updates.automaticallyChecksForUpdates = true
        XCTAssertTrue(coordinator.automaticallyChecksForUpdates)
    }

    /// The toggle is a pass-through to the updater, so the coordinator has to announce the
    /// change itself — otherwise the checkbox stays checked while automatic checks are off.
    func testAutomaticUpdateToggleAnnouncesTheChangeToTheSettingsWindow() {
        let coordinator = makeCoordinator(updates: UpdateControlStub())
        var announcements = 0
        let subscription = coordinator.objectWillChange.sink { announcements += 1 }
        defer { subscription.cancel() }

        coordinator.automaticallyChecksForUpdates = false

        XCTAssertEqual(announcements, 1)
    }

    // MARK: 显隐快捷键

    func testApplyShortcutRejectionNeverReachesRegistrar() {
        let store = makeStore()
        var registrarCalls = 0
        let coordinator = makeCoordinator(store: store, hotKeys: { _ in
            registrarCalls += 1
            return .registered
        })

        let result = coordinator.applyEdgeToggleShortcut(
            StoredHotKeyShortcut(keyCode: 0, carbonModifiers: 0, glyphs: "A")
        )

        guard case .failure(let error) = result else { return XCTFail("无主修饰键的组合必须被拒") }
        XCTAssertEqual(error, .rejected(.missingPrimaryModifier))
        XCTAssertEqual(registrarCalls, 0, "纯校验被拒时不许碰真实注册")
        XCTAssertNil(store.edgeToggleShortcut)
    }

    func testApplyShortcutRegistrationFailureLeavesStoreUnchanged() {
        let store = makeStore()
        let coordinator = makeCoordinator(store: store, hotKeys: { _ in .registrationFailed(-9878) })

        let result = coordinator.applyEdgeToggleShortcut(
            StoredHotKeyShortcut(keyCode: 40, carbonModifiers: UInt32(cmdKey | controlKey), glyphs: "⌃⌘K")
        )

        guard case .failure(let error) = result else { return XCTFail("注册失败必须上报") }
        XCTAssertEqual(error, .registrationFailed)
        XCTAssertNil(store.edgeToggleShortcut, "注册失败不许落盘")
    }

    func testApplyShortcutSuccessPersistsAndResetRemoves() {
        let store = makeStore()
        var registered: [GlobalHotKeyShortcut] = []
        let coordinator = makeCoordinator(store: store, hotKeys: { shortcut in
            registered.append(shortcut)
            return .registered
        })

        let custom = StoredHotKeyShortcut(keyCode: 40, carbonModifiers: UInt32(cmdKey | controlKey), glyphs: "⌃⌘K")
        if case .failure = coordinator.applyEdgeToggleShortcut(custom) { XCTFail("合法组合应当成功") }
        XCTAssertEqual(store.edgeToggleShortcut, custom)
        XCTAssertEqual(registered.last?.keyCode, 40)
        XCTAssertEqual(registered.last?.signature, GlobalHotKeyShortcut.edgeAutoHideMode.signature, "换键不换身份")

        if case .failure = coordinator.applyEdgeToggleShortcut(nil) { XCTFail("恢复默认应当成功") }
        XCTAssertNil(store.edgeToggleShortcut)
        XCTAssertEqual(registered.last, .edgeAutoHideMode)
    }

    private func makeCoordinator(
        store: AppSettingsStore? = nil,
        launch: LaunchServiceStub? = nil,
        native: NativeDockPreferencesServicing? = nil,
        updates: UpdateControlStub? = nil,
        subscriptions: SubscriptionSubmitterStub? = nil,
        feedback: FeedbackSubmitterStub? = nil,
        hotKeys: ((GlobalHotKeyShortcut) -> GlobalHotKeyMonitor.RegistrationStatus)? = nil
    ) -> SettingsCoordinator {
        SettingsCoordinator(
            store: store ?? makeStore(),
            launchAtLoginService: launch ?? LaunchServiceStub(state: .off),
            nativeDockPreferencesService: native ?? NativeDockServiceStub(),
            updateService: updates ?? UpdateControlStub(),
            subscriptionSubmitter: subscriptions ?? SubscriptionSubmitterStub(),
            feedbackSubmitter: feedback ?? FeedbackSubmitterStub(),
            hotKeyRegistrar: hotKeys ?? { _ in .registered }
        )
    }

    private func makeStore(
        launchAtLogin: Bool = false,
        nativeDelay: Double = AppSettingsStore.defaultNativeDockAutoHideDelay
    ) -> AppSettingsStore {
        let suite = "SettingsCoordinatorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(launchAtLogin, forKey: "com.tungsten.edge.launchAtLogin")
        defaults.set(nativeDelay, forKey: "com.tungsten.edge.autoHide.nativeDock.delay")
        return AppSettingsStore(defaults: defaults)
    }
}

@MainActor
private final class LaunchServiceStub: LaunchAtLoginServicing {
    var state: LaunchAtLoginState
    var stateAfterSet: LaunchAtLoginState?
    var setError: Error?

    init(state: LaunchAtLoginState) {
        self.state = state
    }

    func currentState() async -> LaunchAtLoginState { state }

    func setEnabled(_ enabled: Bool) throws {
        if let setError { throw setError }
        state = stateAfterSet ?? (enabled ? .on : .off)
    }

    func openSystemSettings() {}
}

@MainActor
private final class NativeDockServiceStub: NativeDockPreferencesServicing {
    let isAvailable: Bool
    var states: [NativeDockAutohideState?]
    var applyError: Error?
    var appliedDelays: [Double] = []
    var appliedRecommendations: [NativeDockRecommendations] = []
    private(set) var restoreCount = 0

    init(isAvailable: Bool = true, states: [NativeDockAutohideState?] = []) {
        self.isAvailable = isAvailable
        self.states = states
    }

    func apply(delay: Double) throws {
        appliedDelays.append(delay)
        if let applyError { throw applyError }
    }

    func apply(recommendations: NativeDockRecommendations) throws {
        appliedRecommendations.append(recommendations)
        if let delay = recommendations.autoHideDelay { appliedDelays.append(delay) }
        if let applyError { throw applyError }
    }

    func restoreAutohideToSystemDefault() async throws {
        restoreCount += 1
        if let applyError { throw applyError }
    }

    func currentAutohideState() async -> NativeDockAutohideState? {
        states.isEmpty ? nil : states.removeFirst()
    }

    func openSystemSettings() -> Bool { true }
}

private actor ControlledLaunchStateReader {
    private var nextID = 0
    private var continuations: [Int: CheckedContinuation<LaunchAtLoginState, Never>] = [:]

    func read() async -> LaunchAtLoginState {
        let id = nextID
        nextID += 1
        return await withCheckedContinuation { continuations[id] = $0 }
    }

    func waitForReadCount(_ count: Int) async {
        while nextID < count { await Task.yield() }
    }

    func resume(id: Int, state: LaunchAtLoginState) {
        continuations.removeValue(forKey: id)?.resume(returning: state)
    }
}

@MainActor
private final class ControlledLaunchService: LaunchAtLoginServicing {
    private let reader: ControlledLaunchStateReader

    init(reader: ControlledLaunchStateReader) {
        self.reader = reader
    }

    func currentState() async -> LaunchAtLoginState { await reader.read() }
    func setEnabled(_ enabled: Bool) throws {}
    func openSystemSettings() {}
}

private actor ControlledNativeDockStateReader {
    private var nextID = 0
    private var continuations: [Int: CheckedContinuation<NativeDockAutohideState?, Never>] = [:]

    func read() async -> NativeDockAutohideState? {
        let id = nextID
        nextID += 1
        return await withCheckedContinuation { continuations[id] = $0 }
    }

    func waitForReadCount(_ count: Int) async {
        while nextID < count { await Task.yield() }
    }

    func resume(id: Int, state: NativeDockAutohideState?) {
        continuations.removeValue(forKey: id)?.resume(returning: state)
    }
}

@MainActor
private final class ControlledNativeDockService: NativeDockPreferencesServicing {
    let isAvailable = true
    private let reader: ControlledNativeDockStateReader
    private(set) var appliedDelays: [Double] = []
    private(set) var appliedRecommendations: [NativeDockRecommendations] = []
    private(set) var restoreCount = 0

    init(reader: ControlledNativeDockStateReader) {
        self.reader = reader
    }

    func apply(delay: Double) throws { appliedDelays.append(delay) }

    func apply(recommendations: NativeDockRecommendations) throws {
        appliedRecommendations.append(recommendations)
        if let delay = recommendations.autoHideDelay { appliedDelays.append(delay) }
    }
    func restoreAutohideToSystemDefault() async throws { restoreCount += 1 }
    func currentAutohideState() async -> NativeDockAutohideState? { await reader.read() }
    func openSystemSettings() -> Bool { true }
}

private final class SubscriptionSubmitterStub: SubscriptionSubmitting, @unchecked Sendable {
    var outcome: SubscriptionOutcome = .created
    var error: Error?
    private(set) var submitCount = 0
    private(set) var lastEmail: String?
    private(set) var lastFirstLaunchDate: Date?

    func submit(email: String, firstLaunchDate: Date?) async throws -> SubscriptionOutcome {
        submitCount += 1
        lastEmail = email
        lastFirstLaunchDate = firstLaunchDate
        if let error { throw error }
        return outcome
    }
}

@MainActor
private final class UpdateControlStub: UpdateControlling {
    var canCheckForUpdates = true
    var pendingUpdateVersion: String?
    var isPendingUpdateReadyToInstall = false
    var automaticallyChecksForUpdates = true
    var automaticallyDownloadsUpdates = true
    private(set) var checkCount = 0

    private let subject = PassthroughSubject<Void, Never>()
    var changes: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }

    func checkForUpdates() { checkCount += 1 }
}

private enum TestError: Error {
    case failed
}


/// 反馈提交替身：记录草稿、可脚本化失败。
private final class FeedbackSubmitterStub: FeedbackSubmitting {
    private(set) var drafts: [FeedbackDraft] = []
    var error: Error?

    func submit(_ draft: FeedbackDraft) async throws {
        if let error { throw error }
        drafts.append(draft)
    }
}
