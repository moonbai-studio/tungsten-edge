import AppKit
import Combine
import CoreGraphics
import XCTest

final class SelfSettingsWindowTests: XCTestCase {
    private let screenA = "display-a"
    private let screenB = "display-b"
    private let screenC = "display-c"

    // MARK: - 1. makeStripItem

    func testMakeStripItemIdentityIsolationAndCanMinimize() {
        let minimizable = SelfSettingsWindow.State(
            status: .active,
            displayUUID: screenA,
            canMinimize: true
        )
        let item = SelfSettingsWindow.makeStripItem(state: minimizable, appName: "Tungsten Edge", pid: 999)
        XCTAssertEqual(item.id, "self-settings")
        XCTAssertNil(item.bundleIdentifier)
        XCTAssertEqual(item.appID, "self-settings")
        XCTAssertEqual(item.sameAppCardCount, 1)
        XCTAssertFalse(item.showsTitle)
        XCTAssertFalse(item.isAppLevelFallback)
        XCTAssertTrue(item.canMinimize)
        XCTAssertFalse(item.canHide)
        XCTAssertTrue(item.canClose)
        XCTAssertTrue(item.isOnDesktop)
        XCTAssertEqual(item.status, WindowStatus.active.rawValue)
        XCTAssertEqual(item.displayUUID, screenA)
        XCTAssertEqual(item.actionWindowID, "self-settings")
        XCTAssertEqual(item.memberWindowIDs, ["self-settings"])
        XCTAssertEqual(item.title, SelfSettingsWindow.displayTitle(appName: "Tungsten Edge"))
        XCTAssertTrue(SelfSettingsWindow.isSettingsWindow(item))

        let blocked = SelfSettingsWindow.State(
            status: .active,
            displayUUID: screenA,
            canMinimize: false
        )
        let blockedItem = SelfSettingsWindow.makeStripItem(state: blocked, appName: "Tungsten Edge", pid: 999)
        XCTAssertFalse(blockedItem.canMinimize)
        XCTAssertTrue(blockedItem.isOnDesktop)

        let minimized = SelfSettingsWindow.State(
            status: .minimized,
            displayUUID: screenB,
            canMinimize: false
        )
        let minimizedItem = SelfSettingsWindow.makeStripItem(state: minimized, appName: "Tungsten Edge", pid: 999)
        XCTAssertEqual(minimizedItem.status, WindowStatus.minimized.rawValue)
        XCTAssertFalse(minimizedItem.canMinimize)
        XCTAssertFalse(minimizedItem.isOnDesktop)
    }

    // MARK: - 2. tapAction

    func testTapActionFourQuadrants() {
        XCTAssertEqual(
            SelfSettingsWindow.tapAction(for: .init(status: .active, displayUUID: screenA, canMinimize: true)),
            .minimize
        )
        XCTAssertEqual(
            SelfSettingsWindow.tapAction(for: .init(status: .active, displayUUID: screenA, canMinimize: false)),
            .activate
        )
        XCTAssertEqual(
            SelfSettingsWindow.tapAction(for: .init(status: .inactive, displayUUID: screenA, canMinimize: true)),
            .activate
        )
        XCTAssertEqual(
            SelfSettingsWindow.tapAction(for: .init(status: .inactive, displayUUID: screenA, canMinimize: false)),
            .activate
        )
        XCTAssertEqual(
            SelfSettingsWindow.tapAction(for: .init(status: .minimized, displayUUID: screenA, canMinimize: false)),
            .activate
        )
        XCTAssertEqual(
            SelfSettingsWindow.tapAction(for: .init(status: .minimized, displayUUID: screenA, canMinimize: true)),
            .activate
        )
    }

    // MARK: - 3. StripRefreshKey, rendersSame, isRenderedOnBar, reanchoredLabelFollowRestWidth

    func testCanMinimizeChangeInvalidatesOnlyOwningBarInPerDisplayMode() {
        let canMin = SelfSettingsWindow.makeStripItem(
            state: .init(status: .active, displayUUID: screenA, canMinimize: true),
            appName: "Tungsten Edge",
            pid: 999
        )
        let blocked = SelfSettingsWindow.makeStripItem(
            state: .init(status: .active, displayUUID: screenA, canMinimize: false),
            appName: "Tungsten Edge",
            pid: 999
        )
        XCTAssertFalse(canMin.rendersSame(as: blocked))

        let connected: Set<String> = [screenA, screenB]
        let scopeA = StripRefreshKey.Scope.display(uuid: screenA, connectedUUIDs: connected)
        let scopeB = StripRefreshKey.Scope.display(uuid: screenB, connectedUUIDs: connected)

        let keyA1 = makeRefreshKey(items: [canMin], scope: scopeA)
        let keyA2 = makeRefreshKey(items: [blocked], scope: scopeA)
        XCTAssertNotEqual(keyA1, keyA2)

        let keyB1 = makeRefreshKey(items: [canMin], scope: scopeB)
        let keyB2 = makeRefreshKey(items: [blocked], scope: scopeB)
        XCTAssertEqual(keyB1, keyB2)
    }

    func testIsRenderedOnBarAcrossThreeDisplaysAndUnplugFallback() {
        let topologyABC = SelfSettingsWindow.BarTopology(
            connectedUUIDs: [screenA, screenB, screenC],
            activeUUIDs: [screenA, screenB, screenC],
            fallbackUUID: screenA
        )
        let onA = SelfSettingsWindow.LayoutSignal(isOpen: true, displayUUID: screenA)
        let onB = SelfSettingsWindow.LayoutSignal(isOpen: true, displayUUID: screenB)

        // Opening on A -> moving to B flips only A and B; third screen C stays false.
        XCTAssertTrue(SelfSettingsWindow.isRenderedOnBar(
            signal: onA, placement: .allScreensPerDisplay, displayUUID: screenA, topology: topologyABC
        ))
        XCTAssertFalse(SelfSettingsWindow.isRenderedOnBar(
            signal: onA, placement: .allScreensPerDisplay, displayUUID: screenB, topology: topologyABC
        ))
        XCTAssertFalse(SelfSettingsWindow.isRenderedOnBar(
            signal: onA, placement: .allScreensPerDisplay, displayUUID: screenC, topology: topologyABC
        ))

        XCTAssertFalse(SelfSettingsWindow.isRenderedOnBar(
            signal: onB, placement: .allScreensPerDisplay, displayUUID: screenA, topology: topologyABC
        ))
        XCTAssertTrue(SelfSettingsWindow.isRenderedOnBar(
            signal: onB, placement: .allScreensPerDisplay, displayUUID: screenB, topology: topologyABC
        ))
        XCTAssertFalse(SelfSettingsWindow.isRenderedOnBar(
            signal: onB, placement: .allScreensPerDisplay, displayUUID: screenC, topology: topologyABC
        ))

        // Unplugging B while settings window is frozen on B: fallback bar A becomes true,
        // and closing settings flips A true -> false so A shrinks back.
        let topologyAfterUnplug = SelfSettingsWindow.BarTopology(
            connectedUUIDs: [screenA, screenC],
            activeUUIDs: [screenA, screenC],
            fallbackUUID: screenA
        )
        let baselineAfterUnplugA = SelfSettingsWindow.isRenderedOnBar(
            signal: onB, placement: .allScreensPerDisplay, displayUUID: screenA, topology: topologyAfterUnplug
        )
        let baselineAfterUnplugC = SelfSettingsWindow.isRenderedOnBar(
            signal: onB, placement: .allScreensPerDisplay, displayUUID: screenC, topology: topologyAfterUnplug
        )
        XCTAssertTrue(baselineAfterUnplugA)
        XCTAssertFalse(baselineAfterUnplugC)

        let afterCloseA = SelfSettingsWindow.isRenderedOnBar(
            signal: .closed, placement: .allScreensPerDisplay, displayUUID: screenA, topology: topologyAfterUnplug
        )
        XCTAssertFalse(afterCloseA)
        XCTAssertNotEqual(baselineAfterUnplugA, afterCloseA)
    }

    func testReanchoredLabelFollowRestWidthTracksNewCardCountWithoutSnapback() {
        // Mid-animation: chip1 grew from 60 -> 80 (+20pt) while total strip grew by a 40pt Settings card
        // (old rest 300 -> new rest 340, measured at this instant = 340 + 20 = 360).
        let start: [String: CGFloat] = ["chip-1": 60, "chip-2": 100]
        let liveAtAdd: [String: CGFloat] = ["chip-1": 80, "chip-2": 95] // currentDelta = +15
        let reanchoredOnAdd = SelfSettingsWindow.reanchoredLabelFollowRestWidth(
            measuredWidth: 355,
            labelBoxStart: start,
            labelBoxLive: liveAtAdd
        )
        XCTAssertEqual(reanchoredOnAdd, 340, accuracy: 0.001)

        // Subsequent tick: chip1 reaches 100 (+40), chip2 reaches 90 (-10) => newDelta = +30.
        // Bar advances to 340 + 30 = 370 (never snapping back to old rest 300 + 30 = 330).
        let nextDelta: CGFloat = (100 - 60) + (90 - 100)
        XCTAssertEqual(reanchoredOnAdd + nextDelta, 370, accuracy: 0.001)

        // Card removed mid-animation (40pt removed): measured = 300 + 30 = 330 -> rest = 300.
        let liveAtRemove: [String: CGFloat] = ["chip-1": 100, "chip-2": 90]
        let reanchoredOnRemove = SelfSettingsWindow.reanchoredLabelFollowRestWidth(
            measuredWidth: 330,
            labelBoxStart: start,
            labelBoxLive: liveAtRemove
        )
        XCTAssertEqual(reanchoredOnRemove, 300, accuracy: 0.001)
    }

    // MARK: - 4. Focus bar & stale prediction cleanup

    func testFocusBarAndStaleOptimisticPredictionCutoff() {
        let t1 = Date(timeIntervalSince1970: 100)
        let t2 = Date(timeIntervalSince1970: 101)
        let t3 = Date(timeIntervalSince1970: 102)

        let extWindow = externalItem("tabgrp-ext", status: .active, display: screenA)

        // Earlier external optimistic .active prediction exists; settings window takes focus at t2.
        let initialOptimistic: [String: OptimisticWindowState] = [
            "tabgrp-ext": OptimisticWindowState(status: .active, createdAt: t1)
        ]
        let pruned = SelfSettingsWindow.pruningStaleActivePredictions(initialOptimistic, activatedAt: t2)
        XCTAssertTrue(pruned.isEmpty)

        let activeSettings = SelfSettingsWindow.State(status: .active, displayUUID: screenA, canMinimize: true)
        let projectedWhenActive = SelfSettingsWindow.projectStripItems(
            [extWindow],
            selfSettings: activeSettings,
            appName: "Tungsten Edge",
            pid: 999
        )
        XCTAssertEqual(projectedWhenActive.first(where: { $0.id == "tabgrp-ext" })?.status, WindowStatus.inactive.rawValue)
        XCTAssertEqual(
            FrontWindowIndicatorDecision.frontWindowChipIDs(items: projectedWhenActive, optimisticStates: pruned),
            [SelfSettingsWindow.chipID]
        )

        // After settings is active, clicking external card writes a newer prediction at t3 -> bar moves immediately.
        let newerOptimistic: [String: OptimisticWindowState] = [
            "tabgrp-ext": OptimisticWindowState(status: .active, createdAt: t3)
        ]
        XCTAssertEqual(
            FrontWindowIndicatorDecision.frontWindowChipIDs(items: projectedWhenActive, optimisticStates: newerOptimistic),
            ["tabgrp-ext"]
        )

        // Late handoff prediction from external action dispatched at t1 arrives after settings took
        // focus at t2 (even if settings later resigned at t3): discarded via session-level cutoff.
        XCTAssertTrue(
            SelfSettingsWindow.shouldDiscardHandoffPrediction(
                dispatchedAt: t1,
                lastSelfSettingsActivatedAt: t2
            )
        )
        XCTAssertTrue(
            SelfSettingsWindow.shouldDiscardHandoffPrediction(
                dispatchedAt: t2,
                lastSelfSettingsActivatedAt: t2
            )
        )
        XCTAssertFalse(
            SelfSettingsWindow.shouldDiscardHandoffPrediction(
                dispatchedAt: t3,
                lastSelfSettingsActivatedAt: t2
            )
        )
        XCTAssertFalse(
            SelfSettingsWindow.shouldDiscardHandoffPrediction(
                dispatchedAt: t1,
                lastSelfSettingsActivatedAt: nil
            )
        )
    }

    // MARK: - 5. Drag & membership isolation

    @MainActor
    func testDragAndMembershipIsolation() {
        _ = NSApplication.shared
        let settingsItem = SelfSettingsWindow.makeStripItem(
            state: .init(status: .active, displayUUID: screenA, canMinimize: true),
            appName: "Tungsten Edge",
            pid: 999
        )
        let normalItem = externalItem("tabgrp-1", status: .inactive, display: screenA)

        XCTAssertFalse(DragController.canStash(settingsItem))
        XCTAssertTrue(DragController.canStash(normalItem))

        // Persistable order excludes "self-settings".
        let persisted = StripOrdering.persistableLiveOrder(
            ["tabgrp-1", SelfSettingsWindow.chipID, "app-com.example.kept"],
            keptIDs: ["com.example.kept"]
        )
        XCTAssertEqual(persisted, ["tabgrp-1", "app-com.example.kept"])

        // Pre-populate self bundleID in DrawerStore and KeptAppStore to ensure reordering /
        // dragging the settings chip never mutates either store or stableKeptAppOrder.
        let suite = "test-self-settings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let selfBundle = DockWindowEligibilityPolicy.selfBundleIdentifier
        let drawerStore = DrawerStore(defaults: defaults)
        let keptStore = KeptAppStore(defaults: defaults)
        let messagingStore = MessagingAppStore(defaults: defaults)
        let membership = AppMembershipController(
            keptAppStore: keptStore,
            drawerStore: drawerStore,
            messagingStore: messagingStore
        )

        keptStore.add("com.example.kept")
        keptStore.add(selfBundle)
        drawerStore.add(selfBundle)

        let keptBefore = keptStore.bundleIDs
        let drawerBefore = drawerStore.bundleIDs

        let orderStore = StripOrderStore(
            defaults: defaults,
            keptIDsProvider: { Set(keptStore.bundleIDs) },
            stableKeptOrderProvider: { keptStore.bundleIDs },
            bootTimeProvider: { 12345 }
        )
        let stableBefore = orderStore.stableKeptAppOrder
        let currentIDs = ["tabgrp-1", "app-com.example.kept", SelfSettingsWindow.chipID]
        let appKeys = [
            "tabgrp-1": "com.example.app",
            "app-com.example.kept": "com.example.kept",
            SelfSettingsWindow.chipID: SelfSettingsWindow.orderAppKey
        ]
        orderStore.sync(current: currentIDs, appKeyOf: appKeys)
        orderStore.reorder(
            draggedID: SelfSettingsWindow.chipID,
            relativeTo: "tabgrp-1",
            after: false,
            current: currentIDs
        )
        XCTAssertEqual(keptStore.bundleIDs, keptBefore)
        XCTAssertEqual(drawerStore.bundleIDs, drawerBefore)
        XCTAssertEqual(orderStore.stableKeptAppOrder, stableBefore)

        // Dragging the settings chip over a drop zone / visible stash surface on another screen
        // does not mutate stores or fire cross-screen drop.
        let stashRectB = CGRect(x: 900, y: 0, width: 60, height: 60)
        let controller = DragController(
            drawerStore: drawerStore,
            messagingStore: messagingStore,
            membershipController: membership,
            dropZonesProvider: { _ in [stashRectB] },
            screensProvider: { NSScreen.screens },
            visibleStashRectsProvider: { [stashRectB] }
        )
        var crossDrops: [(String, String)] = []
        controller.onCrossStripDrop = { payload, uuid in
            crossDrops.append((payload.id, uuid))
        }
        controller.displayUUIDForLocation = { pt in pt.x >= 500 ? self.screenB : self.screenA }
        controller.activeStripDisplayUUIDsProvider = { [self.screenA, self.screenB] }

        let payload = DragPayload(
            source: .strip,
            id: settingsItem.id,
            bundleID: settingsItem.bundleIdentifier ?? "",
            item: settingsItem,
            visualKind: .stripChip,
            canExternalDrop: DragController.canStash(settingsItem)
        )
        controller.beginDrag(
            payload: payload,
            stripSurfaceID: "strip-A",
            stripDisplayUUID: screenA,
            startScreenLocation: CGPoint(x: 100, y: 20),
            grabOffset: .zero,
            sourceScreenRect: CGRect(x: 80, y: 0, width: 40, height: 40),
            pose: .resting,
            snapshot: stubSnapshot()
        )
        // Move to screen B outside stash surface -> screen B may claim.
        controller.claimStripSurface("strip-B", displayUUID: screenB)
        controller.updateLocationForTesting(CGPoint(x: 600, y: 20))
        XCTAssertEqual(controller.activeStripSurfaceID, "strip-B")

        // Move onto screen B's visible stash surface -> claim revokes back to strip-A; release does not cross-drop.
        controller.updateLocationForTesting(CGPoint(x: 920, y: 20))
        XCTAssertEqual(controller.activeStripSurfaceID, "strip-A")
        controller.endDrag(at: CGPoint(x: 920, y: 20))
        XCTAssertTrue(crossDrops.isEmpty)
        XCTAssertEqual(keptStore.bundleIDs, keptBefore)
        XCTAssertEqual(drawerStore.bundleIDs, drawerBefore)
        controller.cancelDrag()

        // DockSnapshot never includes self-settings, so WindowListMenuPlan never surfaces it.
        let snapshot = DockSnapshot(
            windows: [
                WindowID(rawValue: "tabgrp-1"): WindowRecord(
                    id: WindowID(rawValue: "tabgrp-1"),
                    appID: AppID(rawValue: "com.example.app"),
                    pid: 100,
                    bundleIdentifier: "com.example.app",
                    title: "Doc",
                    bounds: nil,
                    status: .inactive,
                    cgWindowID: 1,
                    groupID: "tabgrp-1"
                )
            ],
            orderedWindowIDs: [WindowID(rawValue: "tabgrp-1")]
        )
        XCTAssertTrue(
            WindowListMenuPlan.entries(
                snapshot: snapshot,
                bundleID: selfBundle,
                fallbackTitle: "Tungsten Edge"
            ).isEmpty
        )
    }

    // MARK: - 6. Cross-display geometry (vertically stacked displays with distinct visibleFrames)

    func testMovedAppKitFrameAcrossVerticallyStackedDisplays() {
        // Primary display (bottom): AppKit (0, 0, 1920, 1080), menu bar 25pt top, Dock 70pt bottom.
        //   visibleAppKit = (0, 70, 1920, 985)  -> Quartz (0, 25, 1920, 985)
        // Secondary display (top): AppKit (240, 1080, 1440, 900), menu bar 25pt top, no bottom Dock.
        //   frameQuartz = (240, -900, 1440, 900)
        //   visibleAppKit = (240, 1080, 1440, 875) -> Quartz (240, -875, 1440, 875)
        let primaryHeight: CGFloat = 1080
        let primaryAppKit = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let primaryVisibleAppKit = CGRect(x: 0, y: 70, width: 1920, height: 985)
        let secondaryAppKit = CGRect(x: 240, y: 1080, width: 1440, height: 900)
        let secondaryVisibleAppKit = CGRect(x: 240, y: 1080, width: 1440, height: 875)

        let table = WindowDisplayAttribution.Table(
            displays: [
                .init(
                    uuid: screenA,
                    cgFrame: WindowLiftAvoidance.quartzFrame(fromAppKit: primaryAppKit, primaryScreenHeight: primaryHeight),
                    visibleCGFrame: WindowLiftAvoidance.quartzFrame(fromAppKit: primaryVisibleAppKit, primaryScreenHeight: primaryHeight)
                ),
                .init(
                    uuid: screenB,
                    cgFrame: WindowLiftAvoidance.quartzFrame(fromAppKit: secondaryAppKit, primaryScreenHeight: primaryHeight),
                    visibleCGFrame: WindowLiftAvoidance.quartzFrame(fromAppKit: secondaryVisibleAppKit, primaryScreenHeight: primaryHeight)
                )
            ],
            primaryUUID: screenA
        )

        // Case A: fits cleanly inside target visible frame (repairedFrame == nil -> convertedAppKitFrame used).
        let normalWindow = CGRect(x: 200, y: 300, width: 560, height: 520)
        let movedNormal = SelfSettingsWindow.movedAppKitFrame(
            windowAppKitFrame: normalWindow,
            sourceDisplayUUID: screenA,
            targetDisplayUUID: screenB,
            targetVisibleAppKitFrame: secondaryVisibleAppKit,
            titlebarHeight: 52,
            table: table,
            primaryScreenHeight: primaryHeight
        )
        guard let movedNormal else {
            XCTFail("Expected non-nil moved frame when no repair is needed")
            return
        }
        XCTAssertEqual(movedNormal.size, normalWindow.size)
        XCTAssertTrue(secondaryVisibleAppKit.contains(movedNormal))
        let movedNormalQuartz = WindowLiftAvoidance.quartzFrame(fromAppKit: movedNormal, primaryScreenHeight: primaryHeight)
        XCTAssertTrue(WindowDisplayMove.landedOnTarget(actual: movedNormalQuartz, target: screenB, table: table))

        // Case B: target visible frame is smaller than table's visibleCGFrame (triggers repairedFrame clamping).
        let tighterVisibleAppKit = CGRect(x: 340, y: 1200, width: 500, height: 420)
        let movedClamped = SelfSettingsWindow.movedAppKitFrame(
            windowAppKitFrame: normalWindow,
            sourceDisplayUUID: screenA,
            targetDisplayUUID: screenB,
            targetVisibleAppKitFrame: tighterVisibleAppKit,
            titlebarHeight: 52,
            table: table,
            primaryScreenHeight: primaryHeight
        )
        guard let movedClamped else {
            XCTFail("Expected non-nil clamped frame")
            return
        }
        XCTAssertLessThanOrEqual(movedClamped.width, tighterVisibleAppKit.width)
        XCTAssertLessThanOrEqual(movedClamped.height, tighterVisibleAppKit.height)
        XCTAssertGreaterThanOrEqual(movedClamped.minX, tighterVisibleAppKit.minX)
        XCTAssertLessThanOrEqual(movedClamped.maxX, tighterVisibleAppKit.maxX)
        XCTAssertGreaterThanOrEqual(movedClamped.minY, tighterVisibleAppKit.minY)
        XCTAssertLessThanOrEqual(movedClamped.maxY, tighterVisibleAppKit.maxY)

        // Case C: missing target display returns nil.
        XCTAssertNil(
            SelfSettingsWindow.movedAppKitFrame(
                windowAppKitFrame: normalWindow,
                sourceDisplayUUID: screenA,
                targetDisplayUUID: "display-missing",
                targetVisibleAppKitFrame: secondaryVisibleAppKit,
                titlebarHeight: 52,
                table: table,
                primaryScreenHeight: primaryHeight
            )
        )
    }

    // MARK: - 7. Regression: attached NSAlert sheet cleanup on close & reopen (P1)

    @MainActor
    func testDismissAttachedSheetsClearsRemoveIconAlertBeforeReopen() {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 420, height: 300),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        // Case 1: sheet presented across run-loop turn, then closed via taskbar & reopened.
        window.makeKeyAndOrderFront(nil)
        var responses: [NSApplication.ModalResponse] = []
        let alert = NSAlert()
        alert.messageText = "Remove Custom Icon?"
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Remove Icon")
        alert.beginSheetModal(for: window) { response in
            responses.append(response)
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertNotNil(window.attachedSheet)
        XCTAssertEqual(window.sheets.count, 1)

        SelfSettingsWindow.dismissAttachedSheets(on: window)
        window.close()
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))

        XCTAssertNil(window.attachedSheet)
        XCTAssertTrue(window.sheets.isEmpty)
        XCTAssertFalse(alert.window.isVisible)
        XCTAssertEqual(responses, [.cancel])

        // Case 2: same-turn close & immediate reopen before the sheet run-loop turn completes.
        var immediateResponses: [NSApplication.ModalResponse] = []
        let immediateAlert = NSAlert()
        immediateAlert.messageText = "Remove Custom Icon?"
        immediateAlert.addButton(withTitle: "Cancel")
        immediateAlert.addButton(withTitle: "Remove Icon")
        immediateAlert.beginSheetModal(for: window) { response in
            immediateResponses.append(response)
        }
        SelfSettingsWindow.dismissAttachedSheets(on: window)
        window.close()
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))

        XCTAssertNil(window.attachedSheet)
        XCTAssertTrue(window.sheets.isEmpty)
        XCTAssertFalse(immediateAlert.window.isVisible)
        XCTAssertEqual(immediateResponses, [.cancel])

        // Generation / host / response guard rejects stale callbacks after close & reopen.
        XCTAssertTrue(
            SelfSettingsWindow.shouldApplyRemoveIconConfirmation(
                response: .alertSecondButtonReturn,
                capturedGeneration: 3,
                currentGeneration: 3,
                hostMatches: true,
                iconPickerIdle: true
            )
        )
        XCTAssertFalse(
            SelfSettingsWindow.shouldApplyRemoveIconConfirmation(
                response: .cancel,
                capturedGeneration: 3,
                currentGeneration: 3,
                hostMatches: true,
                iconPickerIdle: true
            )
        )
        XCTAssertFalse(
            SelfSettingsWindow.shouldApplyRemoveIconConfirmation(
                response: .alertSecondButtonReturn,
                capturedGeneration: 3,
                currentGeneration: 4,
                hostMatches: true,
                iconPickerIdle: true
            )
        )
        XCTAssertFalse(
            SelfSettingsWindow.shouldApplyRemoveIconConfirmation(
                response: .alertSecondButtonReturn,
                capturedGeneration: 3,
                currentGeneration: 3,
                hostMatches: false,
                iconPickerIdle: true
            )
        )
        XCTAssertFalse(
            SelfSettingsWindow.shouldApplyRemoveIconConfirmation(
                response: .alertSecondButtonReturn,
                capturedGeneration: 3,
                currentGeneration: 3,
                hostMatches: true,
                iconPickerIdle: false
            )
        )
    }

    // MARK: - 8. Regression: pendingDisplayUUID pruned via DisplayTopologyStore.$table (P2)

    @MainActor
    func testPendingDisplayUUIDClearedWhenTargetUnpluggedThenReplugged() {
        let displayA = WindowDisplayAttribution.Display(
            uuid: screenA,
            cgFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080)
        )
        let displayB = WindowDisplayAttribution.Display(
            uuid: screenB,
            cgFrame: CGRect(x: 1920, y: 0, width: 1440, height: 900)
        )
        let snapshotAB = ScreenTopologySnapshot(
            physicalDisplayCount: 2,
            identifiedDisplayUUIDs: [screenA, screenB],
            attributionTable: .init(displays: [displayA, displayB], primaryUUID: screenA)
        )
        let snapshotA = ScreenTopologySnapshot(
            physicalDisplayCount: 1,
            identifiedDisplayUUIDs: [screenA],
            attributionTable: .init(displays: [displayA], primaryUUID: screenA)
        )

        let topologyStore = DisplayTopologyStore(initialSnapshot: snapshotAB)
        let publisher = topologyStore.$table
            .removeDuplicates()
            .dropFirst()
            .eraseToAnyPublisher()

        // Session 1: minimized on A, dragged to B -> B unplugged -> B replugged.
        var pendingDisplayUUID: String? = screenB
        var observedTables: [WindowDisplayAttribution.Table] = []
        var cancellable: AnyCancellable? = publisher.sink { updatedTable in
            observedTables.append(updatedTable)
            pendingDisplayUUID = SelfSettingsWindow.reconciledPendingDisplayUUID(
                pendingDisplayUUID,
                in: updatedTable
            )
        }
        // Subscribing drops the initial value and keeps pending B intact.
        XCTAssertTrue(observedTables.isEmpty)
        XCTAssertEqual(pendingDisplayUUID, screenB)

        // Unplugging B updates DisplayTopologyStore; pending B clears synchronously even if
        // a replug arrives before the next run-loop turn.
        topologyStore.apply(snapshotA)
        XCTAssertNil(pendingDisplayUUID)

        // Replugging B must not revive the cleared pending target.
        topologyStore.apply(snapshotAB)
        XCTAssertNil(pendingDisplayUUID)
        XCTAssertEqual(observedTables.count, 2)

        // Session 2 (simulating close & reopen of Settings reusing the same publisher):
        // re-subscribing still drops current [A, B] and reacts to a new unplug of B.
        cancellable?.cancel()
        pendingDisplayUUID = screenB
        cancellable = publisher.sink { updatedTable in
            pendingDisplayUUID = SelfSettingsWindow.reconciledPendingDisplayUUID(
                pendingDisplayUUID,
                in: updatedTable
            )
        }
        XCTAssertEqual(pendingDisplayUUID, screenB)

        topologyStore.apply(snapshotA)
        XCTAssertNil(pendingDisplayUUID)
        cancellable?.cancel()
    }

    // MARK: - Helpers

    private func makeRefreshKey(items: [StripItem], scope: StripRefreshKey.Scope) -> StripRefreshKey {
        StripRefreshKey(
            items: items,
            trashAbsorbedIDs: [],
            scope: scope,
            messagingBundleIDs: [],
            heldTitles: [:],
            optimisticStates: [:],
            noWindowHomeByBundle: [:],
            launchingBundleIDs: []
        )
    }

    private func externalItem(_ id: String, status: WindowStatus, display: String?) -> StripItem {
        StripItem(record: WindowRecord(
            id: WindowID(rawValue: id),
            appID: AppID(rawValue: "com.example.app"),
            pid: 42,
            bundleIdentifier: "com.example.app",
            title: "External Window",
            bounds: CGRect(x: 0, y: 0, width: 640, height: 480),
            status: status,
            cgWindowID: 7,
            groupID: id,
            displayUUID: display
        ))
    }

    private func stubSnapshot(side: Int = 1) -> CarrierSnapshot {
        let context = CGContext(
            data: nil,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: 4 * side,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return CarrierSnapshot(
            image: context.makeImage()!,
            size: CGSize(width: side, height: side),
            contentSize: CGSize(width: side, height: side),
            scale: 1
        )
    }
}
