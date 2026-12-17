import Combine
import XCTest
@testable import macos_dock_cc_v2

@MainActor
final class DisplayTopologyStoreTests: XCTestCase {
    func testApplyUpdatesLatestSnapshotAndPublishedTableTogether() {
        let initial = snapshot(uuid: "A", physicalCount: 1)
        let updated = snapshot(uuid: "B", physicalCount: 2)
        let store = DisplayTopologyStore(initialSnapshot: initial)

        store.apply(updated)

        XCTAssertEqual(store.latestSnapshot, updated)
        XCTAssertEqual(store.table, updated.attributionTable)
    }

    func testApplyingSameTableDoesNotPublishAgain() {
        let initial = snapshot(uuid: "A", physicalCount: 1)
        let sameTable = ScreenTopologySnapshot(
            physicalDisplayCount: 2,
            identifiedDisplayUUIDs: initial.identifiedDisplayUUIDs,
            attributionTable: initial.attributionTable
        )
        let store = DisplayTopologyStore(initialSnapshot: initial)
        var publications = 0
        let subscription = store.$table.dropFirst().sink { _ in publications += 1 }

        store.apply(sameTable)

        XCTAssertEqual(store.latestSnapshot, sameTable)
        XCTAssertEqual(publications, 0)
        withExtendedLifetime(subscription) {}
    }

    private func snapshot(uuid: String, physicalCount: Int) -> ScreenTopologySnapshot {
        let display = WindowDisplayAttribution.Display(
            uuid: uuid,
            cgFrame: CGRect(x: 0, y: 0, width: 100, height: 100)
        )
        let table = WindowDisplayAttribution.Table(displays: [display], primaryUUID: uuid)
        return ScreenTopologySnapshot(
            physicalDisplayCount: physicalCount,
            identifiedDisplayUUIDs: [uuid],
            attributionTable: table
        )
    }

    func testMultiDisplayRoutingUpdatesOnExclusionAndTopologyChanges() {
        let dA = WindowDisplayAttribution.Display(uuid: "A", cgFrame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let dB = WindowDisplayAttribution.Display(uuid: "B", cgFrame: CGRect(x: 100, y: 0, width: 100, height: 100))
        let dC = WindowDisplayAttribution.Display(uuid: "C", cgFrame: CGRect(x: 200, y: 0, width: 100, height: 100))
        let snapABC = ScreenTopologySnapshot(
            physicalDisplayCount: 3,
            identifiedDisplayUUIDs: ["A", "B", "C"],
            attributionTable: WindowDisplayAttribution.Table(displays: [dA, dB, dC], primaryUUID: "A")
        )
        let store = DisplayTopologyStore(initialSnapshot: snapABC)
        XCTAssertEqual(store.activeMultiDisplayUUIDs, ["A", "B", "C"])
        XCTAssertEqual(store.fallbackMultiDisplayUUID, "A")

        store.updateMultiDisplayExclusions(["A"])
        XCTAssertEqual(store.activeMultiDisplayUUIDs, ["B", "C"])
        XCTAssertEqual(store.fallbackMultiDisplayUUID, "B")

        let snapAC = ScreenTopologySnapshot(
            physicalDisplayCount: 2,
            identifiedDisplayUUIDs: ["A", "C"],
            attributionTable: WindowDisplayAttribution.Table(displays: [dA, dC], primaryUUID: "A")
        )
        store.apply(snapAC)
        XCTAssertEqual(store.activeMultiDisplayUUIDs, ["C"])
        XCTAssertEqual(store.fallbackMultiDisplayUUID, "C")
    }
}
