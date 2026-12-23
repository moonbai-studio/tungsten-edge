import XCTest
@testable import macos_dock_cc_v2

@MainActor
final class DrawerOrderStoreTests: XCTestCase {

    private func makeDefaults() -> UserDefaults {
        let suite = "test-drawer-order-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func testReorderOperatesOnFullOrderAndKeepsHiddenMembersRelative() {
        let store = DrawerOrderStore(defaults: makeDefaults())
        store.sync(members: ["a", "hidden-1", "hidden-2", "b"])

        store.reorder(draggedID: "a", relativeTo: "b", after: true)

        XCTAssertEqual(store.order, ["hidden-1", "hidden-2", "b", "a"])
    }

    /// A drop on the capsule writes no order: this is what puts newcomers last, in drag order, and
    /// leaves an app already in the drawer where it is.
    func testNewMembersJoinLastAndMembersKeepTheirPlace() {
        let store = DrawerOrderStore(defaults: makeDefaults())
        store.sync(members: ["a", "b", "c"])
        store.reorder(draggedID: "c", relativeTo: "a", after: false)

        XCTAssertEqual(store.reconciled(members: ["a", "b", "c", "new-1", "new-2"]),
                       ["c", "a", "b", "new-1", "new-2"])
    }

    func testReorderPersistsAcrossReload() {
        let defaults = makeDefaults()
        let store = DrawerOrderStore(defaults: defaults)
        store.sync(members: ["a", "hidden", "b"])
        store.reorder(draggedID: "b", relativeTo: "a", after: false)

        let reloaded = DrawerOrderStore(defaults: defaults)
        XCTAssertEqual(reloaded.order, ["b", "a", "hidden"])
    }
}
