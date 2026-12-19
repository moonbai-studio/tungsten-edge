import CoreGraphics
import XCTest
@testable import macos_dock_cc_v2

final class StripRefreshKeyTests: XCTestCase {
    private let screenA = "display-a"
    private let screenB = "display-b"
    private var scopeA: StripRefreshKey.Scope { .display(uuid: screenA, connectedUUIDs: [screenA, screenB]) }

    func testMovingAWindowInsideItsScreenLeavesEveryScopeEqual() {
        let before = [window("w1", display: screenA), window("w2", display: screenB)]
        let after = [window("w1", display: screenA, bounds: CGRect(x: 300, y: 40, width: 800, height: 600)),
                     window("w2", display: screenB, bounds: CGRect(x: 10, y: 10, width: 500, height: 400))]
        for scope in [scopeA, .allWindows] {
            XCTAssertEqual(key(before, scope: scope), key(after, scope: scope))
        }
    }

    func testPerDisplayIgnoresTitleStatusAndFocusOnAnotherConnectedScreen() {
        let before = [window("w1", display: screenA), window("w2", display: screenB)]
        let renamed = [window("w1", display: screenA), window("w2", display: screenB, title: "Renamed")]
        let focused = [window("w1", display: screenA), window("w2", display: screenB, status: .active)]
        let minimized = [window("w1", display: screenA), window("w2", display: screenB, status: .minimized)]
        for next in [renamed, focused, minimized] {
            XCTAssertEqual(key(before, scope: scopeA), key(next, scope: scopeA))
            XCTAssertNotEqual(key(before, scope: .allWindows), key(next, scope: .allWindows))
        }
    }

    func testPerDisplaySeesItsOwnScreenUnknownAndDisconnectedScreens() {
        for display in [screenA, nil, "display-unplugged"] {
            let before = [window("w1", display: display)]
            let after = [window("w1", display: display, title: "Renamed")]
            XCTAssertNotEqual(key(before, scope: scopeA), key(after, scope: scopeA), "display \(String(describing: display))")
        }
    }

    func testAppLevelFallbackOnAnotherScreenStillCounts() {
        let before = [window("app-com.example.app", display: screenB, cgWindowID: nil)]
        let after = [window("app-com.example.app", display: screenB, title: "Renamed", cgWindowID: nil)]
        XCTAssertTrue(before[0].isAppLevelFallback)
        XCTAssertNotEqual(key(before, scope: scopeA), key(after, scope: scopeA))
    }

    func testMessagingWindowsCountEverywhereIncludingTheirFrames() {
        let before = [window("w1", display: screenB, bundleID: "com.example.chat")]
        let moved = [window("w1", display: screenB, bundleID: "com.example.chat",
                            bounds: CGRect(x: 0, y: 0, width: 1200, height: 900))]
        XCTAssertNotEqual(key(before, scope: scopeA, messaging: ["com.example.chat"]),
                          key(moved, scope: scopeA, messaging: ["com.example.chat"]))
    }

    func testOpeningClosingOrMovingAcrossScreensChangesEveryBar() {
        let base = [window("w1", display: screenA), window("w2", display: screenB)]
        let opened = base + [window("w3", display: screenB)]
        let closed = [base[0]]
        let crossed = [window("w1", display: screenA), window("w2", display: "display-c")]
        let hidden = [window("w1", display: screenA), window("w2", display: screenB, status: .hidden)]
        for next in [opened, closed, crossed, hidden] {
            XCTAssertNotEqual(key(base, scope: scopeA), key(next, scope: scopeA))
        }
    }

    func testRuntimeOverlaysChangeTheKey() {
        let items = [window("w1", display: screenB)]
        let base = key(items, scope: scopeA)
        let optimistic = StripRefreshKey(
            items: items, trashAbsorbedIDs: [], scope: scopeA, messagingBundleIDs: [], heldTitles: [:],
            optimisticStates: ["w1": OptimisticWindowState(status: .active, createdAt: Date(timeIntervalSince1970: 1))],
            noWindowHomeByBundle: [:], launchingBundleIDs: [])
        let launching = StripRefreshKey(
            items: items, trashAbsorbedIDs: [], scope: scopeA, messagingBundleIDs: [], heldTitles: [:],
            optimisticStates: [:], noWindowHomeByBundle: [:], launchingBundleIDs: ["com.example.app"])
        let home = StripRefreshKey(
            items: items, trashAbsorbedIDs: [], scope: scopeA, messagingBundleIDs: [], heldTitles: [:],
            optimisticStates: [:], noWindowHomeByBundle: ["com.example.app": screenA], launchingBundleIDs: [])
        let trash = StripRefreshKey(
            items: items, trashAbsorbedIDs: [WindowID(rawValue: "cgw-9")], scope: scopeA, messagingBundleIDs: [],
            heldTitles: [:], optimisticStates: [:], noWindowHomeByBundle: [:], launchingBundleIDs: [])
        for next in [optimistic, launching, home, trash] { XCTAssertNotEqual(base, next) }
    }

    func testHeldTitlesOnlyCountForCardsThisBarDraws() {
        let items = [window("w1", display: screenA), window("w2", display: screenB)]
        func held(_ titles: [String: String]) -> StripRefreshKey {
            StripRefreshKey(items: items, trashAbsorbedIDs: [], scope: scopeA, messagingBundleIDs: [],
                            heldTitles: titles, optimisticStates: [:], noWindowHomeByBundle: [:], launchingBundleIDs: [])
        }
        XCTAssertEqual(held([:]), held(["w2": "◐"]))
        XCTAssertNotEqual(held([:]), held(["w1": "◐"]))
    }

    func testRendersSameIgnoresOnlyBounds() {
        let base = window("w1", display: screenA)
        XCTAssertTrue(base.rendersSame(as: window("w1", display: screenA, bounds: .zero)))
        XCTAssertFalse(base.rendersSame(as: window("w1", display: screenA, title: "Other")))
        XCTAssertFalse(base.rendersSame(as: window("w1", display: screenA, status: .minimized)))
        XCTAssertFalse(base.rendersSame(as: window("w1", display: screenB)))
    }

    private func key(_ items: [StripItem], scope: StripRefreshKey.Scope, messaging: Set<String> = []) -> StripRefreshKey {
        StripRefreshKey(items: items, trashAbsorbedIDs: [], scope: scope, messagingBundleIDs: messaging,
                        heldTitles: [:], optimisticStates: [:], noWindowHomeByBundle: [:], launchingBundleIDs: [])
    }

    private func window(
        _ id: String,
        display: String?,
        title: String = "Window",
        status: WindowStatus = .inactive,
        bundleID: String = "com.example.app",
        bounds: CGRect = CGRect(x: 0, y: 0, width: 640, height: 480),
        cgWindowID: CGWindowID? = 7
    ) -> StripItem {
        StripItem(record: WindowRecord(
            id: WindowID(rawValue: id), appID: AppID(rawValue: bundleID), pid: 42, bundleIdentifier: bundleID,
            title: title, bounds: bounds, status: status, cgWindowID: cgWindowID, groupID: id, displayUUID: display))
    }
}
