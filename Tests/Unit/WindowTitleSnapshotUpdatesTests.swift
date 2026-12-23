import Combine
import XCTest
@testable import macos_dock_cc_v2

final class WindowTitleSnapshotUpdatesTests: XCTestCase {
    @MainActor
    func testDrawerIgnoresWindowTitleAndFocusChanges() {
        for settleEnabled in [true, false] {
            let driver = Driver()
            driver.settleEnabled = settleEnabled
            let drawer = driver.updates.drawerPresentation
            drawer.updateLaunching(["com.example.terminal"])
            var windowGateChanges = 0
            var launchChanges = 0
            let windows = drawer.objectWillChange.sink { windowGateChanges += 1 }
            let launches = drawer.launches.objectWillChange.sink { launchChanges += 1 }
            defer { windows.cancel(); launches.cancel() }

            driver.update(at: 1) { $0.windows[driver.windowID]?.title = "Renamed" }
            driver.update(at: 2) { $0.windows[driver.siblingID]?.status = .active }

            XCTAssertEqual(driver.rawSnapshots.count, 3)
            XCTAssertEqual(windowGateChanges, 0)
            XCTAssertEqual(launchChanges, 0)
        }
    }

    @MainActor
    func testDrawerPublishesLaunchAndFirstRealWindowSeparately() {
        for settleEnabled in [true, false] {
            let bundleID = "com.example.terminal"
            let driver = Driver(bundleID: bundleID)
            driver.settleEnabled = settleEnabled
            let realWindow = driver.updates.snapshot.windows[driver.windowID]!
            let drawer = driver.updates.drawerPresentation
            var windowGates: [Set<String>] = []
            var launchSets: [Set<String>] = []
            let windows = drawer.$windowBacked.dropFirst().sink { windowGates.append($0) }
            let launches = drawer.launches.$bundleIDs.dropFirst().sink { launchSets.append($0) }
            defer { windows.cancel(); launches.cancel() }

            driver.update(at: 1) { $0 = .empty }
            drawer.updateLaunching([bundleID])
            drawer.updateLaunching([bundleID])
            XCTAssertEqual(drawer.launches.bundleIDs, [bundleID])
            XCTAssertTrue(drawer.windowBacked.isEmpty)

            driver.update(at: 2) { snapshot in
                var fallback = realWindow
                fallback.cgWindowID = nil
                fallback.groupID = "app-\(bundleID)"
                snapshot.orderedWindowIDs = [driver.windowID]
                snapshot.windows[driver.windowID] = fallback
            }
            XCTAssertTrue(drawer.windowBacked.isEmpty)

            driver.update(at: 3) { $0.windows[driver.windowID] = realWindow }
            XCTAssertEqual(drawer.windowBacked, [bundleID])
            XCTAssertEqual(drawer.launches.bundleIDs, [bundleID])

            drawer.updateLaunching([])
            XCTAssertTrue(drawer.windowBacked.isEmpty)
            XCTAssertTrue(drawer.launches.bundleIDs.isEmpty)
            XCTAssertEqual(windowGates, [[bundleID], []])
            XCTAssertEqual(launchSets, [[bundleID], []])
        }
    }

    @MainActor
    func testFinderTracksZeroToOneRealWindowWithoutPublishingLaunchChanges() {
        for settleEnabled in [true, false] {
            let finder = FinderTaskbarPolicy.bundleID
            let driver = Driver(bundleID: finder)
            driver.settleEnabled = settleEnabled
            let drawer = driver.updates.drawerPresentation
            let realWindow = driver.updates.snapshot.windows[driver.windowID]!
            var fallback = realWindow
            fallback.cgWindowID = nil
            fallback.groupID = "app-\(finder)"
            var windowGates: [Set<String>] = []
            var launchChanges = 0
            let windows = drawer.$windowBacked.sink { windowGates.append($0) }
            let launches = drawer.launches.objectWillChange.sink { launchChanges += 1 }
            defer { windows.cancel(); launches.cancel() }

            driver.update(at: 1) { $0.orderedWindowIDs = [driver.windowID] }
            driver.update(at: 2) { $0.windows[driver.windowID] = fallback }
            driver.update(at: 3) { $0.windows[driver.windowID] = realWindow }

            XCTAssertEqual(windowGates, [[finder], [], [finder]])
            XCTAssertEqual(drawer.windowBacked, [finder])
            XCTAssertEqual(launchChanges, 0)
        }
    }

    @MainActor
    func testRawTitlesKeepPublishingAfterFreezeWithoutPresentationOrLayoutUpdates() {
        let driver = Driver()
        driver.freeze()
        for tick in 5...104 {
            let title = tick.isMultiple(of: 2) ? "◐" : "◑"
            driver.update(at: Double(tick) / 2) { $0.windows[driver.windowID]?.title = title }
            XCTAssertEqual(driver.updates.snapshot.windows[driver.windowID]?.title, title)
            XCTAssertEqual(driver.rawSnapshots.last?.windows[driver.windowID]?.title, title)
            XCTAssertEqual(driver.updates.heldTitles, [driver.chipID: "◑"])
        }
        XCTAssertEqual(driver.rawSnapshots.count, 100)
        XCTAssertEqual(driver.presentationUpdates, 0)
        XCTAssertTrue(driver.layoutUpdates.isEmpty)
        XCTAssertEqual(driver.updates.suppressedSnapshotCount, 100)
        XCTAssertEqual(driver.updates.lastSuppressedChipIDs, [driver.chipID])

        driver.update(at: 54)
        XCTAssertEqual(driver.updates.heldTitles, [:])
        XCTAssertEqual(driver.presentationUpdates, 1)
        XCTAssertTrue(driver.layoutUpdates.isEmpty)
        XCTAssertEqual(driver.rawSnapshots.count, 100)
    }

    @MainActor
    func testFrozenTabGroupMemberTitleDoesNotInvalidateButChangingRepresentativeDoes() {
        let driver = Driver(hasBackgroundTab: true)
        driver.freeze()
        driver.update(at: 2.5) { $0.windows[driver.tabID]?.title = "Renamed background tab" }
        XCTAssertEqual(driver.presentationUpdates, 0)
        XCTAssertTrue(driver.layoutUpdates.isEmpty)
        XCTAssertEqual(driver.updates.lastSuppressedChipIDs, [driver.chipID])
        driver.update(at: 3) {
            $0.windows[driver.windowID]?.status = .minimized
            $0.windows[driver.tabID]?.status = .active
        }
        driver.assertOnePresentationAndLayout()
    }

    @MainActor
    func testOtherTitleStateDisplayIdentityOrOrderingChangesStillPublish() {
        let changes: [(Driver, inout DockSnapshot) -> Void] = [
            { driver, snapshot in snapshot.windows[driver.siblingID]?.title = "New title" },
            { driver, snapshot in snapshot.windows[driver.windowID]?.status = .minimized },
            { driver, snapshot in snapshot.windows[driver.windowID]?.displayUUID = "other" },
            { driver, snapshot in snapshot.windows[driver.windowID]?.groupID = "new-group" },
            { _, snapshot in snapshot.orderedWindowIDs.reverse() },
            { driver, snapshot in
                snapshot.windows.removeValue(forKey: driver.siblingID)
                snapshot.orderedWindowIDs.removeAll { $0 == driver.siblingID }
            }
        ]
        for change in changes {
            let driver = Driver()
            driver.freeze()
            driver.update(at: 2.5) { snapshot in
                snapshot.windows[driver.windowID]?.title = "◑"
                change(driver, &snapshot)
            }
            driver.assertOnePresentationAndLayout()
        }
    }

    @MainActor
    func testEnteringFreezePublishesBothOnce() {
        let driver = Driver()
        driver.freeze(resetCounts: false)
        XCTAssertEqual(driver.updates.heldTitles, [driver.chipID: "◑"])
        driver.assertOnePresentationAndLayout()
    }

    @MainActor
    func testMessagingMainWindowCanChangeEvenWhenTitleIsFrozen() {
        let driver = Driver(bundleID: "com.example.chat")
        driver.freeze()
        driver.update(at: 2.25) { $0.windows[driver.windowID]?.title = "◑" }
        let before = driver.updates.snapshot
        driver.messagingBundleIDs = ["com.example.chat"]
        driver.update(at: 2.5) { $0.windows[driver.windowID]?.title = "Chat" }
        func mainWindow(in snapshot: DockSnapshot) -> String? {
            MessagingMainWindowDecision.mainWindowID(
                bundleID: "com.example.chat",
                windows: StripItem.items(from: snapshot).map {
                    .init(id: $0.id, title: $0.title, isMinimized: false, area: 100)
                },
                titleMatchesAppName: { $0 == "Chat" }
            )
        }
        XCTAssertNil(mainWindow(in: before))
        XCTAssertEqual(mainWindow(in: driver.updates.snapshot), driver.chipID)
        XCTAssertEqual(driver.updates.heldTitles, [driver.chipID: "◑"])
        driver.assertOnePresentationAndLayout()
    }

    @MainActor
    func testFrozenFinderTitleStillPublishesTrashAbsorptionChange() {
        let driver = Driver(bundleID: FinderTaskbarPolicy.bundleID)
        driver.freeze()
        driver.update(at: 2.5) { $0.windows[driver.windowID]?.title = "Trash" }
        XCTAssertEqual(driver.updates.heldTitles, [driver.chipID: "◑"])
        XCTAssertEqual(TrashWindowAbsorption.absorbedWindowIDs(in: driver.updates.snapshot, trashTitles: ["Trash"]),
                       [driver.windowID])
        driver.assertOnePresentationAndLayout()
    }

    @MainActor
    func testDisabledSettlingPublishesEveryRawChange() {
        let driver = Driver()
        driver.settleEnabled = false
        driver.freeze(resetCounts: false)
        driver.update(at: 2.5) { $0.windows[driver.windowID]?.title = "◑" }
        XCTAssertTrue(driver.updates.heldTitles.isEmpty)
        XCTAssertEqual(driver.presentationUpdates, 2)
        XCTAssertEqual(driver.layoutUpdates.count, 2)
        XCTAssertEqual(driver.rawSnapshots.count, 2)
    }

    @MainActor
    private final class Driver {
        let updates = WindowTitleSnapshotUpdates()
        let windowID = WindowID(rawValue: "window")
        let tabID = WindowID(rawValue: "tab")
        let siblingID = WindowID(rawValue: "sibling")
        let chipID = "group"
        var messagingBundleIDs: [String] = []
        var settleEnabled = true
        var presentationUpdates = 0
        var rawSnapshots: [DockSnapshot] = []
        var layoutUpdates: [[WindowID]] = []
        private var subscriptions = Set<AnyCancellable>()

        init(bundleID: String = "com.example.terminal", hasBackgroundTab: Bool = false) {
            updates.$snapshot.dropFirst().sink { [weak self] in self?.rawSnapshots.append($0) }
                .store(in: &subscriptions)
            updates.layoutWindowIDs.dropFirst().sink { [weak self] in self?.layoutUpdates.append($0) }
                .store(in: &subscriptions)
            update(at: 0) { snapshot in
                let ids = [windowID, siblingID] + (hasBackgroundTab ? [tabID] : [])
                snapshot.orderedWindowIDs = ids
                for (index, id) in ids.enumerated() {
                    snapshot.windows[id] = WindowRecord(id: id, appID: AppID(rawValue: bundleID), pid: 42,
                        bundleIdentifier: bundleID, title: id == windowID ? "◐" : "Other window", bounds: nil,
                        status: id == tabID ? .minimized : .inactive, cgWindowID: UInt32(index + 1),
                        groupID: id == siblingID ? "other-group" : chipID)
                }
            }
        }

        func update(at time: TimeInterval, change: (inout DockSnapshot) -> Void = { _ in }) {
            var snapshot = updates.snapshot
            change(&snapshot)
            updates.update(snapshot, now: time, settleEnabled: settleEnabled,
                           messagingBundleIDs: messagingBundleIDs) { presentationUpdates += 1 }
        }

        func freeze(resetCounts: Bool = true) {
            for tick in 1...4 {
                if tick == 4 { reset() }
                update(at: Double(tick) / 2) { $0.windows[windowID]?.title = tick.isMultiple(of: 2) ? "◐" : "◑" }
            }
            if resetCounts { reset() }
        }

        func assertOnePresentationAndLayout() {
            XCTAssertEqual(presentationUpdates, 1)
            XCTAssertEqual(layoutUpdates, [updates.snapshot.orderedWindowIDs])
        }

        private func reset() {
            presentationUpdates = 0
            rawSnapshots.removeAll()
            layoutUpdates.removeAll()
        }
    }
}
