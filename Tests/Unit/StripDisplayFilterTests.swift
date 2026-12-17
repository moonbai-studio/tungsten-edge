import XCTest

final class StripDisplayFilterTests: XCTestCase {
    private let onA = StripDisplayFilter(scope: "A", connectedUUIDs: ["A", "B"], primaryUUID: "A")
    private let onB = StripDisplayFilter(scope: "B", connectedUUIDs: ["A", "B"], primaryUUID: "A")

    func testLaunchersShowEverywhere() {
        XCTAssertTrue(onA.shows(.launcher))
        XCTAssertTrue(onB.shows(.launcher))
        XCTAssertTrue(StripDisplayFilter.unfiltered.shows(.launcher))
    }

    func testNilScopeShowsEverything() {
        let filter = StripDisplayFilter(scope: nil, connectedUUIDs: ["A", "B"], primaryUUID: "A")
        XCTAssertTrue(filter.shows(.window(displayUUID: "B")))
        XCTAssertTrue(filter.shows(.window(displayUUID: nil)))
        XCTAssertTrue(filter.shows(.runningWithoutWindow(displayUUID: nil)))
        XCTAssertTrue(StripDisplayFilter.unfiltered.shows(.window(displayUUID: "Z")))
    }

    func testWindowShowsOnlyOnItsOwnDisplay() {
        XCTAssertTrue(onA.shows(.window(displayUUID: "A")))
        XCTAssertFalse(onB.shows(.window(displayUUID: "A")))
        XCTAssertTrue(onB.shows(.window(displayUUID: "B")))
        XCTAssertFalse(onA.shows(.window(displayUUID: "B")))
    }

    /// 有运行圆点但没窗口（应用级兜底卡 / 在运行的保留占位）→ 只在一条上：窗口最后所在的屏，读不到落主屏。
    func testRunningWithoutWindowShowsOnItsHomeElsePrimary() {
        XCTAssertTrue(onA.shows(.runningWithoutWindow(displayUUID: nil)))
        XCTAssertFalse(onB.shows(.runningWithoutWindow(displayUUID: nil)))
        XCTAssertFalse(onA.shows(.runningWithoutWindow(displayUUID: "B")))
        XCTAssertTrue(onB.shows(.runningWithoutWindow(displayUUID: "B")))
        XCTAssertTrue(onA.shows(.runningWithoutWindow(displayUUID: "GONE")))
    }

    /// 读不到位置 → 落主屏（菜单栏屏），别的屏不画。
    func testUnknownDisplayFallsToPrimary() {
        XCTAssertTrue(onA.shows(.window(displayUUID: nil)))
        XCTAssertFalse(onB.shows(.window(displayUUID: nil)))
    }

    /// 归属键指向已拔掉的屏 → 同样落主屏。
    func testDisconnectedDisplayFallsToPrimary() {
        XCTAssertTrue(onA.shows(.window(displayUUID: "GONE")))
        XCTAssertFalse(onB.shows(.window(displayUUID: "GONE")))
    }

    /// 没有主屏（屏表为空）时未知归属 / 无窗口图标哪都不画——已接受：这只在没有任何屏时发生。
    func testNoPrimaryHidesUnknownEverywhere() {
        let filter = StripDisplayFilter(scope: "A", connectedUUIDs: [], primaryUUID: nil)
        XCTAssertFalse(filter.shows(.window(displayUUID: nil)))
        XCTAssertFalse(filter.shows(.window(displayUUID: "A")))
        XCTAssertFalse(filter.shows(.runningWithoutWindow(displayUUID: nil)))
        XCTAssertTrue(filter.shows(.launcher))
    }

    /// 隐藏主屏任务条（A 仍在物理连接表里，fallback 落到 B）时，A 的窗口不灌进 B，
    /// 只有真正未知归属或已拔掉屏的窗口才落到 B。
    func testExcludedConnectedPrimaryWindowsDoNotSpillOntoFallbackDisplay() {
        let onB = StripDisplayFilter(scope: "B", connectedUUIDs: ["A", "B", "C"], primaryUUID: "B")
        let onC = StripDisplayFilter(scope: "C", connectedUUIDs: ["A", "B", "C"], primaryUUID: "B")
        XCTAssertFalse(onB.shows(.window(displayUUID: "A")))
        XCTAssertFalse(onC.shows(.window(displayUUID: "A")))
        XCTAssertTrue(onB.shows(.window(displayUUID: "B")))
        XCTAssertTrue(onC.shows(.window(displayUUID: "C")))
        XCTAssertTrue(onB.shows(.window(displayUUID: nil)))
        XCTAssertFalse(onC.shows(.window(displayUUID: nil)))
        XCTAssertTrue(onB.shows(.window(displayUUID: "GONE")))
    }

    /// 停用屏上的无窗口运行图标应改落启用兜底栏，而停用屏上的真实窗口仍不灌入启用栏。
    func testRunningWithoutWindowOnDisabledDisplayFallsBackToActiveFallbackDisplay() {
        let onB = StripDisplayFilter(
            scope: "B",
            connectedUUIDs: ["A", "B", "C"],
            activeUUIDs: ["B", "C"],
            primaryUUID: "B"
        )
        let onC = StripDisplayFilter(
            scope: "C",
            connectedUUIDs: ["A", "B", "C"],
            activeUUIDs: ["B", "C"],
            primaryUUID: "B"
        )
        XCTAssertTrue(onB.shows(.runningWithoutWindow(displayUUID: "A")))
        XCTAssertFalse(onC.shows(.runningWithoutWindow(displayUUID: "A")))
        XCTAssertFalse(onB.shows(.window(displayUUID: "A")))
        XCTAssertFalse(onC.shows(.window(displayUUID: "A")))
    }
}
