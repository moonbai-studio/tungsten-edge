import XCTest

final class TaskbarScreenPlacementTests: XCTestCase {
    // MARK: - resolve

    func testResolveMatchesPinnedScreen() {
        let outcome = TaskbarScreenResolution.resolve(
            pinnedUUID: "B",
            screenUUIDs: ["A", "B", "C"],
            mainIndex: 0
        )
        XCTAssertEqual(outcome, .matched(index: 1))
    }

    func testResolveFallsBackToMainWhenPinnedAbsent() {
        let outcome = TaskbarScreenResolution.resolve(
            pinnedUUID: "X",
            screenUUIDs: ["A", "B"],
            mainIndex: 1
        )
        XCTAssertEqual(outcome, .fallback(index: 1))
    }

    func testResolveFallsBackToZeroWhenMainMissing() {
        let outcome = TaskbarScreenResolution.resolve(
            pinnedUUID: "X",
            screenUUIDs: ["A", "B"],
            mainIndex: nil
        )
        XCTAssertEqual(outcome, .fallback(index: 0))
    }

    func testResolveFallsBackToZeroWhenMainIndexOutOfRange() {
        let outcome = TaskbarScreenResolution.resolve(
            pinnedUUID: "X",
            screenUUIDs: ["A"],
            mainIndex: 5
        )
        XCTAssertEqual(outcome, .fallback(index: 0))
    }

    func testResolveNilUUIDNeverMatches() {
        // 读不出 UUID 的屏（nil）不许被任何固定值匹配到。
        let outcome = TaskbarScreenResolution.resolve(
            pinnedUUID: "X",
            screenUUIDs: [nil, "A"],
            mainIndex: 0
        )
        XCTAssertEqual(outcome, .fallback(index: 0))
    }

    func testResolveEmptyScreensReturnsNil() {
        XCTAssertNil(TaskbarScreenResolution.resolve(pinnedUUID: "X", screenUUIDs: [], mainIndex: nil))
    }

    // MARK: - displayTitles

    func testDisplayTitlesUniqueNamesUntouched() {
        XCTAssertEqual(
            TaskbarScreenResolution.displayTitles(names: ["内建显示器", "LG HDR 4K"]),
            ["内建显示器", "LG HDR 4K"]
        )
    }

    func testDisplayTitlesNumbersDuplicatesFromSecondOccurrence() {
        XCTAssertEqual(
            TaskbarScreenResolution.displayTitles(names: ["LG HDR 4K", "LG HDR 4K", "内建显示器", "LG HDR 4K"]),
            ["LG HDR 4K", "LG HDR 4K (2)", "内建显示器", "LG HDR 4K (3)"]
        )
    }

    // MARK: - placement

    func testOnlyFollowMouseAllowsHoverScreenSwitching() {
        XCTAssertTrue(TaskbarScreenPlacement.followMouse.allowsHoverScreenSwitching)
        let pinned = TaskbarScreenPlacement.pinned(PinnedScreenSelection(uuid: "A", name: "LG"))
        XCTAssertFalse(pinned.allowsHoverScreenSwitching)
        XCTAssertFalse(TaskbarScreenPlacement.allScreens.allowsHoverScreenSwitching)
        XCTAssertFalse(TaskbarScreenPlacement.allScreensPerDisplay.allowsHoverScreenSwitching)
    }

    func testShowsOnEveryDisplayOnlyForAllScreensModes() {
        XCTAssertFalse(TaskbarScreenPlacement.followMouse.showsOnEveryDisplay)
        XCTAssertFalse(TaskbarScreenPlacement.pinned(PinnedScreenSelection(uuid: "A", name: "LG")).showsOnEveryDisplay)
        XCTAssertTrue(TaskbarScreenPlacement.allScreens.showsOnEveryDisplay)
        XCTAssertTrue(TaskbarScreenPlacement.allScreensPerDisplay.showsOnEveryDisplay)
        XCTAssertEqual(TaskbarScreenPlacement.allScreens.mode, .allScreens)
        XCTAssertEqual(TaskbarScreenPlacement.allScreensPerDisplay.mode, .allScreensPerDisplay)
        XCTAssertNil(TaskbarScreenPlacement.allScreens.pinnedSelection)
    }

    func testModeAndSelectionAccessors() {
        XCTAssertEqual(TaskbarScreenPlacement.followMouse.mode, .followMouse)
        XCTAssertNil(TaskbarScreenPlacement.followMouse.pinnedSelection)
        let selection = PinnedScreenSelection(uuid: "A", name: "LG")
        XCTAssertEqual(TaskbarScreenPlacement.pinned(selection).mode, .pinned)
        XCTAssertEqual(TaskbarScreenPlacement.pinned(selection).pinnedSelection, selection)
    }

    // MARK: - 状态菜单子菜单（2026-08-26 入口从设置窗口搬到菜单）

    private let screens = [(uuid: "A", title: "内建显示器"), (uuid: "B", title: "LG HDR 4K")]

    func testMenuHiddenWithSingleScreenAndFollowMouse() {
        let presentation = TaskbarScreenMenuPresentation(
            placement: .followMouse,
            connectedScreens: [(uuid: "A", title: "内建显示器")]
        )
        XCTAssertTrue(presentation.isHidden)
    }

    /// 固定到外接屏后把它拔掉 → 只剩一块屏，但整行必须还在，否则再也切不回「跟随鼠标」。
    func testMenuVisibleWithSingleScreenWhilePinned() {
        let presentation = TaskbarScreenMenuPresentation(
            placement: .pinned(PinnedScreenSelection(uuid: "B", name: "LG HDR 4K")),
            connectedScreens: [(uuid: "A", title: "内建显示器")]
        )
        XCTAssertFalse(presentation.isHidden)
    }

    func testMenuVisibleWithTwoScreens() {
        let presentation = TaskbarScreenMenuPresentation(placement: .followMouse, connectedScreens: screens)
        XCTAssertFalse(presentation.isHidden)
    }

    func testFollowMouseIsFirstItemAndCheckedWhenNotPinned() {
        let presentation = TaskbarScreenMenuPresentation(placement: .followMouse, connectedScreens: screens)
        XCTAssertEqual(presentation.items.count, 5)
        XCTAssertEqual(presentation.items[0].selection, .followMouse)
        XCTAssertTrue(presentation.items[0].isChecked)
        XCTAssertEqual(
            presentation.items.map(\.selection),
            [.followMouse, .screen(uuid: "A"), .screen(uuid: "B"), .allScreens, .allScreensPerDisplay]
        )
        XCTAssertFalse(presentation.items[1].isChecked)
        XCTAssertFalse(presentation.items[2].isChecked)
        // Group 2 shows remembered multi-display mode checked but disabled while in followMouse.
        XCTAssertFalse(presentation.items[3].isEnabled)
        XCTAssertFalse(presentation.items[4].isEnabled)
        XCTAssertTrue(presentation.items[4].isChecked)
    }

    func testPinnedScreenIsCheckedAndDisabledAsLastFixedScreen() {
        let presentation = TaskbarScreenMenuPresentation(
            placement: .pinned(PinnedScreenSelection(uuid: "B", name: "LG HDR 4K")),
            connectedScreens: screens,
            lastMultiDisplayMode: .allScreens
        )
        XCTAssertEqual(presentation.items.count, 5)
        XCTAssertFalse(presentation.items[0].isChecked)
        XCTAssertTrue(presentation.items[0].isEnabled)
        XCTAssertFalse(presentation.items[1].isChecked)
        XCTAssertTrue(presentation.items[1].isEnabled)
        XCTAssertTrue(presentation.items[2].isChecked)
        XCTAssertFalse(presentation.items[2].isEnabled)
        // Group 2 keeps lastMultiDisplayMode checked, disabled when only 1 display is selected.
        XCTAssertTrue(presentation.items[3].isChecked)
        XCTAssertFalse(presentation.items[3].isEnabled)
        XCTAssertFalse(presentation.items[4].isChecked)
        XCTAssertFalse(presentation.items[4].isEnabled)
    }

    /// 固定的屏此刻不在场：末尾补一项且保持选中，选择不丢。
    func testAbsentPinnedScreenGetsTrailingCheckedItem() {
        let presentation = TaskbarScreenMenuPresentation(
            placement: .pinned(PinnedScreenSelection(uuid: "Z", name: "Dell U2720Q")),
            connectedScreens: screens
        )
        XCTAssertEqual(presentation.items.count, 6)
        XCTAssertEqual(presentation.items[3].selection, .screen(uuid: "Z"))
        XCTAssertTrue(presentation.items[3].isChecked)
        XCTAssertFalse(presentation.items[3].isEnabled)
        XCTAssertTrue(presentation.items[3].title.contains("Dell U2720Q"))
    }

    func testScreenRowsShowPlainDisplayNamesWithoutPinnedPrefix() {
        let presentation = TaskbarScreenMenuPresentation(
            placement: .pinned(PinnedScreenSelection(uuid: "Z", name: "Dell U2720Q")),
            connectedScreens: screens
        )
        XCTAssertEqual(presentation.items[1].title, "内建显示器")
        XCTAssertEqual(presentation.items[2].title, "LG HDR 4K")
        XCTAssertEqual(
            presentation.items[3].title,
            String(format: String(localized: "%@ (disconnected)"), "Dell U2720Q")
        )
    }

    /// Only 跟随栏 carries the grey hint; its short name does not say the bar waits for a bottom-edge dwell.
    func testOnlyFollowMouseHasHint() {
        let presentation = TaskbarScreenMenuPresentation(placement: .followMouse, connectedScreens: screens)
        XCTAssertEqual(presentation.items[0].hint, String(localized: "Hover a screen's bottom edge to switch"))
        XCTAssertEqual(presentation.items.dropFirst().compactMap(\.hint), [])
    }

    func testMultiDisplayChecksActiveScreensAndEnablesModeGroup() {
        let threeScreens = screens + [(uuid: "C", title: "Dell U2720Q")]
        let presentation = TaskbarScreenMenuPresentation(
            placement: .allScreens,
            connectedScreens: threeScreens,
            excludedMultiDisplayUUIDs: ["B"]
        )
        XCTAssertEqual(
            presentation.items.map { ($0.selection.token, $0.isChecked, $0.isEnabled) }.map { "\($0.0):\($0.1):\($0.2)" },
            [
                "followMouse:false:true",
                "screen:A:true:true",
                "screen:B:false:true",
                "screen:C:true:true",
                "allScreens:true:true",
                "allScreensPerDisplay:false:true",
            ]
        )
    }

    /// 开着「所有屏幕」拔到只剩一块屏：整行必须还在，否则切不回「跟随鼠标」，且多屏模式组禁用。
    func testMenuVisibleWithSingleScreenWhileAllScreens() {
        let presentation = TaskbarScreenMenuPresentation(
            placement: .allScreens,
            connectedScreens: [(uuid: "A", title: "内建显示器")]
        )
        XCTAssertFalse(presentation.isHidden)
        XCTAssertEqual(presentation.items.count, 4)
        XCTAssertTrue(presentation.items[1].isChecked)
        XCTAssertFalse(presentation.items[1].isEnabled)
        XCTAssertFalse(presentation.items[2].isEnabled)
        XCTAssertFalse(presentation.items[3].isEnabled)
    }

    func testRowsSplitIntoTwoTitledGroups() {
        let presentation = TaskbarScreenMenuPresentation(
            placement: .pinned(PinnedScreenSelection(uuid: "Z", name: "Dell U2720Q")),
            connectedScreens: screens
        )
        let kinds: [String] = presentation.rows.map { row in
            switch row {
            case .header: return "header"
            case .separator: return "separator"
            case .option(let item): return item.selection.token
            }
        }
        XCTAssertEqual(kinds, [
            "header", "followMouse", "screen:A", "screen:B", "screen:Z",
            "separator",
            "header", "allScreens", "allScreensPerDisplay",
        ])
        let headers = presentation.rows.compactMap { row -> String? in
            if case let .header(title) = row { return title }
            return nil
        }
        XCTAssertEqual(headers.count, 2)
        XCTAssertNotEqual(headers[0], headers[1])
        XCTAssertFalse(headers.contains { $0.isEmpty })
    }

    func testSelectionTokenRoundTrips() {
        typealias Selection = TaskbarScreenMenuPresentation.Selection
        let all: [Selection] = [.followMouse, .allScreens, .allScreensPerDisplay, .screen(uuid: "37D8832A-2D66-02CA-B9F7-8F30A301B230")]
        for selection in all {
            XCTAssertEqual(Selection(token: selection.token), selection)
        }
        XCTAssertNil(Selection(token: "screen:"))
        XCTAssertNil(Selection(token: "garbage"))
        XCTAssertEqual(Selection.screen(uuid: "A").screenUUID, "A")
        XCTAssertNil(Selection.allScreens.screenUUID)
    }
}
