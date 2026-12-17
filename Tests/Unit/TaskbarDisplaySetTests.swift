import XCTest

final class TaskbarDisplaySetTests: XCTestCase {
    func testDiffKeepsCurrentOrderForAddedAndKept() {
        let diff = TaskbarDisplaySet.diff(previous: ["A", "B", "C"], current: ["C", "D", "A"])
        XCTAssertEqual(diff.added, ["D"])
        XCTAssertEqual(diff.removed, ["B"])
        XCTAssertEqual(diff.kept, ["C", "A"])
    }

    func testDiffEmptyToSomething() {
        let diff = TaskbarDisplaySet.diff(previous: [], current: ["A"])
        XCTAssertEqual(diff, TaskbarDisplaySet.Diff(added: ["A"], removed: [], kept: []))
    }

    func testDesiredUnitKeysSingleUnitForFollowMouseAndPinned() {
        XCTAssertEqual(TaskbarDisplaySet.desiredUnitKeys(placement: .followMouse, connectedKeys: ["A", "B"]), [nil])
        let pinned = TaskbarScreenPlacement.pinned(PinnedScreenSelection(uuid: "B", name: "LG"))
        XCTAssertEqual(TaskbarDisplaySet.desiredUnitKeys(placement: pinned, connectedKeys: ["A", "B"]), [nil])
    }

    func testDesiredUnitKeysOnePerDisplayForAllScreensModes() {
        XCTAssertEqual(TaskbarDisplaySet.desiredUnitKeys(placement: .allScreens, connectedKeys: ["A", "B"]), ["A", "B"])
        XCTAssertEqual(
            TaskbarDisplaySet.desiredUnitKeys(placement: .allScreensPerDisplay, connectedKeys: ["B"]),
            ["B"]
        )
    }

    /// 屏集合空（全拔了 / UUID 全读不到）退化为单单元，任务条不会凭空消失。
    func testDesiredUnitKeysFallsBackToSingleUnitWhenNoDisplays() {
        XCTAssertEqual(TaskbarDisplaySet.desiredUnitKeys(placement: .allScreens, connectedKeys: []), [nil])
    }

    func testDesiredUnitKeysFiltersExcludedMultiDisplayKeys() {
        XCTAssertEqual(
            TaskbarDisplaySet.desiredUnitKeys(
                placement: .allScreens,
                connectedKeys: ["A", "B", "C"],
                excludedMultiDisplayKeys: ["B"]
            ),
            ["A", "C"]
        )
        XCTAssertEqual(
            TaskbarDisplaySet.desiredUnitKeys(
                placement: .allScreensPerDisplay,
                connectedKeys: ["A", "B"],
                excludedMultiDisplayKeys: ["A"]
            ),
            ["B"]
        )
    }

    /// 所有在场屏都被排除时回落到全部在场屏，避免任务条凭空消失。
    func testDesiredUnitKeysFallsBackWhenAllConnectedDisplaysExcluded() {
        XCTAssertEqual(
            TaskbarDisplaySet.desiredUnitKeys(
                placement: .allScreens,
                connectedKeys: ["A", "B"],
                excludedMultiDisplayKeys: ["A", "B"]
            ),
            ["A", "B"]
        )
    }

    func testFallbackDisplayUUIDPrefersPrimaryWhenActiveElseFirstActive() {
        XCTAssertEqual(
            TaskbarDisplaySet.fallbackDisplayUUID(
                connectedKeys: ["A", "B", "C"],
                primaryUUID: "A",
                excludedMultiDisplayKeys: ["B"]
            ),
            "A"
        )
        XCTAssertEqual(
            TaskbarDisplaySet.fallbackDisplayUUID(
                connectedKeys: ["A", "B", "C"],
                primaryUUID: "A",
                excludedMultiDisplayKeys: ["A"]
            ),
            "B"
        )
        XCTAssertEqual(
            TaskbarDisplaySet.fallbackDisplayUUID(
                connectedKeys: ["A", "B"],
                primaryUUID: "A",
                excludedMultiDisplayKeys: ["A", "B"]
            ),
            "A"
        )
    }

    func testSpaceSwitchTargetIgnoresDisabledDisplayInMultiDisplayMode() {
        XCTAssertEqual(
            TaskbarDisplaySet.spaceSwitchTarget(
                displayUUID: "C",
                placement: .allScreensPerDisplay,
                unitKeys: ["A", "B"]
            ),
            .ignore
        )
        XCTAssertEqual(
            TaskbarDisplaySet.spaceSwitchTarget(
                displayUUID: "B",
                placement: .allScreens,
                unitKeys: ["A", "B"]
            ),
            .unit(key: "B")
        )
    }

    func testSpaceSwitchTargetPreservesSingleUnitFallbackInSingleScreenMode() {
        XCTAssertEqual(
            TaskbarDisplaySet.spaceSwitchTarget(
                displayUUID: "C",
                placement: .followMouse,
                unitKeys: [nil]
            ),
            .singleUnitFallback
        )
        XCTAssertEqual(
            TaskbarDisplaySet.spaceSwitchTarget(
                displayUUID: "C",
                placement: .pinned(PinnedScreenSelection(uuid: "A", name: "Built-in")),
                unitKeys: [nil]
            ),
            .singleUnitFallback
        )
    }
}
