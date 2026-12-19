import XCTest

/// 全屏期间的底边热区唤出（`fullscreenEdgeReveal`）——「鼠标移到底边热区，任务条临时
/// 揭幕；离开任务条与热区即收回」。纯值类型，不需要 AppKit 运行时；`EdgeAutoHideRuntimeRules`
/// 是 `@MainActor`（与 `AppSettingsStoreTests` 同一约定）。
/// 运行时侧（武装 / 收回 / 轮询）在 `PanelCoordinator+Visibility`。
@MainActor
final class PanelVisibilityStateTests: XCTestCase {

    // MARK: - 临时揭幕的盖过条件

    /// 揭幕的唯一目的：任务条因全屏而藏时，把它显示出来。
    func testRevealOverridesTheFullscreenHide() {
        var state = PanelVisibilityState()
        state.setFullscreen(true)
        XCTAssertFalse(state.isVisible)

        state.setFullscreenEdgeReveal(true)
        XCTAssertTrue(state.isVisible, "底边热区唤出必须盖过 .fullscreen")
    }

    /// 盖过条件刻意收紧到「隐藏理由恰好是 .fullscreen」：过渡预测期与任何其他
    /// 组合都不让——预测中的一帧闪回正是这套机制要消掉的瑕疵。
    func testRevealDoesNotOverrideTransitionPending() {
        var state = PanelVisibilityState()
        state.setFullscreen(true)
        state.beginFullscreenTransition(generation: 7)
        state.setFullscreenEdgeReveal(true)
        XCTAssertFalse(state.isVisible)
    }

    /// `.edgeAutoHide` 同时在（先自动藏了再进全屏）时，唤醒命中会先清掉它再置揭幕，
    /// 所以「两者都在 + 揭幕」这个组合本身不该显示——它不可达，但锁住语义。
    func testRevealDoesNotOverrideEdgeAutoHideCombo() {
        var state = PanelVisibilityState()
        state.setFullscreen(true)
        state.setEdgeAutoHidden(true)
        state.setFullscreenEdgeReveal(true)
        XCTAssertFalse(state.isVisible)
    }

    /// 唤醒命中瞬间的真实序列：清 `.edgeAutoHide` → 置揭幕 → 只剩 `.fullscreen` → 可见。
    func testWakeSequenceFromAutoHiddenThenFullscreenShowsTheBar() {
        var state = PanelVisibilityState()
        state.setEdgeAutoHidden(true)
        state.setFullscreen(true)
        XCTAssertFalse(state.isVisible)

        state.setEdgeAutoHidden(false)
        state.setFullscreenEdgeReveal(true)
        XCTAssertTrue(state.isVisible)
        XCTAssertEqual(state.hideReasons, [.fullscreen])
    }

    // MARK: - 揭幕的置位与清除

    /// 新进入全屏：上一轮揭幕作废，条必须藏回去。
    func testEnteringFullscreenClearsTheReveal() {
        var state = PanelVisibilityState()
        state.setFullscreenEdgeReveal(true)          // 上一轮的残留（理论上不可达，锁行为）
        state.setFullscreen(true)
        XCTAssertFalse(state.fullscreenEdgeReveal)
        XCTAssertFalse(state.isVisible)
    }

    /// **已在全屏空间里的再次确认不动揭幕**：切应用、5s 对账都会重放 true，
    /// 照清就会把用户刚唤出的条从光标底下收走。
    func testReconfirmingFullscreenKeepsTheReveal() {
        var state = PanelVisibilityState()
        state.setFullscreen(true)
        state.setFullscreenEdgeReveal(true)
        XCTAssertTrue(state.isVisible)

        state.setFullscreen(true)                    // 再次确认（仍是全屏）
        XCTAssertTrue(state.fullscreenEdgeReveal, "重复确认不得收回揭幕")
        XCTAssertTrue(state.isVisible)
    }

    /// 退出全屏：揭幕失去意义（条本来就要回来），清掉——否则下次进全屏会带着它。
    func testExitingFullscreenClearsTheRevealAndShowsTheBar() {
        var state = PanelVisibilityState()
        state.setFullscreen(true)
        state.setFullscreenEdgeReveal(true)

        state.setFullscreen(false)
        XCTAssertFalse(state.fullscreenEdgeReveal)
        XCTAssertTrue(state.isVisible)
    }

    /// 绿灯 / 方向键的预测藏条：过渡期不允许揭，揭幕立即作废。
    func testBeginFullscreenTransitionClearsTheReveal() {
        var state = PanelVisibilityState()
        state.setFullscreen(true)
        state.setFullscreenEdgeReveal(true)

        state.beginFullscreenTransition(generation: 3)
        XCTAssertFalse(state.fullscreenEdgeReveal)
        XCTAssertFalse(state.isVisible)
    }

    // MARK: - 武装规则

    func testCanArmFullscreenWakeWhenHiddenByFullscreenOnly() {
        var state = PanelVisibilityState()
        state.setFullscreen(true)
        XCTAssertTrue(EdgeAutoHideRuntimeRules.canArmFullscreenWake(state: state, delay: 0.2))
    }

    func testCanArmFullscreenWakeAllowsCoexistingEdgeAutoHide() {
        // 先自动藏了再进全屏：唤醒命中时两条理由一起清（见上面的序列测试）。
        var state = PanelVisibilityState()
        state.setEdgeAutoHidden(true)
        state.setFullscreen(true)
        XCTAssertTrue(EdgeAutoHideRuntimeRules.canArmFullscreenWake(state: state, delay: 0.2))
    }

    func testCanArmFullscreenWakeRespectsNeverWakeDelay() {
        // 999 = 只藏不唤：全屏期间同样不唤。
        var state = PanelVisibilityState()
        state.setFullscreen(true)
        XCTAssertFalse(EdgeAutoHideRuntimeRules.canArmFullscreenWake(
            state: state, delay: AppSettingsStore.neverWakeDelay))
    }

    func testCanArmFullscreenWakeAllowsNeverHideDelay() {
        // -1 = 常驻显示：全屏里条还是被藏，唤出按 0s 立即揭（调用方钳延迟）。
        var state = PanelVisibilityState()
        state.setFullscreen(true)
        XCTAssertTrue(EdgeAutoHideRuntimeRules.canArmFullscreenWake(
            state: state, delay: AppSettingsStore.neverHideDelay))
    }

    func testCanArmFullscreenWakeIsFalseWhileAlreadyRevealed() {
        var state = PanelVisibilityState()
        state.setFullscreen(true)
        state.setFullscreenEdgeReveal(true)
        XCTAssertFalse(EdgeAutoHideRuntimeRules.canArmFullscreenWake(state: state, delay: 0.2))
    }

    func testCanArmFullscreenWakeIsFalseDuringTransition() {
        var state = PanelVisibilityState()
        state.setFullscreen(true)
        state.beginFullscreenTransition(generation: 1)
        XCTAssertFalse(EdgeAutoHideRuntimeRules.canArmFullscreenWake(state: state, delay: 0.2))
    }

    func testCanArmFullscreenWakeIsFalseWithInhibitors() {
        var state = PanelVisibilityState()
        state.setFullscreen(true)
        state.setInhibitor(.drawerOpen, active: true)
        XCTAssertFalse(EdgeAutoHideRuntimeRules.canArmFullscreenWake(state: state, delay: 0.2))
    }

    func testCanArmFullscreenWakeIsFalseWhenWindowed() {
        // 常规（非全屏）隐藏归 `canArmWake` 管，这条路不插手。
        var state = PanelVisibilityState()
        state.setEdgeAutoHidden(true)
        XCTAssertFalse(EdgeAutoHideRuntimeRules.canArmFullscreenWake(state: state, delay: 0.2))
    }

    // MARK: - 常规唤醒规则不变（回归锁）

    func testCanArmWakeUnchangedForEdgeAutoHide() {
        var state = PanelVisibilityState()
        state.setEdgeAutoHidden(true)
        XCTAssertTrue(EdgeAutoHideRuntimeRules.canArmWake(state: state, delay: 0.2))
        XCTAssertFalse(EdgeAutoHideRuntimeRules.canArmWake(
            state: state, delay: AppSettingsStore.neverHideDelay))
        XCTAssertFalse(EdgeAutoHideRuntimeRules.canArmWake(
            state: state, delay: AppSettingsStore.neverWakeDelay))
    }

    func testCanArmWakeStillRefusesFullscreen() {
        // 全屏期间的唤出只走新路；老路见到 .fullscreen 一律不武装。
        var state = PanelVisibilityState()
        state.setEdgeAutoHidden(true)
        state.setFullscreen(true)
        XCTAssertFalse(EdgeAutoHideRuntimeRules.canArmWake(state: state, delay: 0.2))
    }
}
