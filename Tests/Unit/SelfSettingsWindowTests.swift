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

    // MARK: - 9. Custom minimize target resolution (multi-display, auto-hide, Reduce Motion)

    func testResolveMinimizeDestinationMultiDisplayAutoHideAndClamping() {
        let screenFrameA = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let screenFrameB = CGRect(x: 1920, y: 0, width: 1440, height: 900)
        let windowOnA = CGRect(x: 400, y: 300, width: 520, height: 480)
        let windowOnB = CGRect(x: 2100, y: 200, width: 520, height: 480)
        let barA = CGRect(x: 660, y: 8, width: 600, height: 54)
        let barB = CGRect(x: 2340, y: 8, width: 600, height: 54)
        let chipA = CGRect(x: 920, y: 15, width: 40, height: 40)
        let chipB = CGRect(x: 2600, y: 15, width: 40, height: 40)

        // Mirrored bars (Mode 3): both render the chip -> pick the bar on the window's screen.
        let mirroredCandidates: [SelfSettingsWindow.MinimizeBarCandidate] = [
            .init(displayUUID: screenA, screenFrame: screenFrameA, rendersSettingsChip: true,
                  isBarVisible: true, chipScreenRect: chipA, barTargetRect: barA),
            .init(displayUUID: screenB, screenFrame: screenFrameB, rendersSettingsChip: true,
                  isBarVisible: true, chipScreenRect: chipB, barTargetRect: barB)
        ]
        XCTAssertEqual(
            SelfSettingsWindow.resolveMinimizeDestination(
                windowFrame: windowOnB,
                windowDisplayUUID: screenB,
                candidates: mirroredCandidates
            ),
            .chip(rect: chipB, screenFrame: screenFrameB)
        )
        XCTAssertEqual(
            SelfSettingsWindow.resolveMinimizeDestination(
                windowFrame: windowOnA,
                windowDisplayUUID: screenA,
                candidates: mirroredCandidates
            ),
            .chip(rect: chipA, screenFrame: screenFrameA)
        )

        // Separate bar per display (Mode 4): only B renders the chip -> picks B.
        let perDisplayCandidates: [SelfSettingsWindow.MinimizeBarCandidate] = [
            .init(displayUUID: screenA, screenFrame: screenFrameA, rendersSettingsChip: false,
                  isBarVisible: true, chipScreenRect: nil, barTargetRect: barA),
            .init(displayUUID: screenB, screenFrame: screenFrameB, rendersSettingsChip: true,
                  isBarVisible: true, chipScreenRect: chipB, barTargetRect: barB)
        ]
        XCTAssertEqual(
            SelfSettingsWindow.resolveMinimizeDestination(
                windowFrame: windowOnB,
                windowDisplayUUID: screenB,
                candidates: perDisplayCandidates
            ),
            .chip(rect: chipB, screenFrame: screenFrameB)
        )

        // Visible single bar pinned on A while window is on B -> still aims at A's visible chip.
        let pinnedOnA: [SelfSettingsWindow.MinimizeBarCandidate] = [
            .init(displayUUID: screenA, screenFrame: screenFrameA, rendersSettingsChip: true,
                  isBarVisible: true, chipScreenRect: chipA, barTargetRect: barA)
        ]
        XCTAssertEqual(
            SelfSettingsWindow.resolveMinimizeDestination(
                windowFrame: windowOnB,
                windowDisplayUUID: screenB,
                candidates: pinnedOnA
            ),
            .chip(rect: chipA, screenFrame: screenFrameA)
        )

        // Scrolled-off chip is clamped to stay within the visible bar's horizontal bounds.
        let offBarChip = CGRect(x: 1400, y: 15, width: 40, height: 40)
        let scrolledResult = SelfSettingsWindow.resolveMinimizeDestination(
            windowFrame: windowOnA,
            windowDisplayUUID: screenA,
            candidates: [
                .init(displayUUID: screenA, screenFrame: screenFrameA, rendersSettingsChip: true,
                      isBarVisible: true, chipScreenRect: offBarChip, barTargetRect: barA)
            ]
        )
        if case let .chip(rect, _) = scrolledResult {
            XCTAssertLessThanOrEqual(rect.maxX, barA.maxX + 0.001)
            XCTAssertGreaterThanOrEqual(rect.minX, barA.minX - 0.001)
        } else {
            XCTFail("Expected clamped .chip destination, got \(scrolledResult)")
        }

        // Visible bar without reported chip rect yet -> centered fallback inside barTargetRect.
        let barFallback = SelfSettingsWindow.resolveMinimizeDestination(
            windowFrame: windowOnA,
            windowDisplayUUID: screenA,
            candidates: [
                .init(displayUUID: screenA, screenFrame: screenFrameA, rendersSettingsChip: true,
                      isBarVisible: true, chipScreenRect: nil, barTargetRect: barA)
            ]
        )
        if case let .chip(rect, _) = barFallback {
            XCTAssertEqual(rect.midX, barA.midX, accuracy: 0.001)
            XCTAssertEqual(rect.midY, barA.midY, accuracy: 0.001)
        } else {
            XCTFail("Expected bar-centered fallback .chip, got \(barFallback)")
        }

        // Auto-hidden bar on same screen -> bottom edge at chip's horizontal position.
        let hiddenSameScreen = SelfSettingsWindow.resolveMinimizeDestination(
            windowFrame: windowOnA,
            windowDisplayUUID: screenA,
            candidates: [
                .init(displayUUID: screenA, screenFrame: screenFrameA, rendersSettingsChip: true,
                      isBarVisible: false, chipScreenRect: chipA, barTargetRect: barA)
            ]
        )
        if case let .hiddenBarEdge(rect, frame) = hiddenSameScreen {
            XCTAssertEqual(frame, screenFrameA)
            XCTAssertEqual(rect.midX, chipA.midX, accuracy: 0.001)
            XCTAssertEqual(rect.minY, screenFrameA.minY, accuracy: 0.001)
        } else {
            XCTFail("Expected .hiddenBarEdge, got \(hiddenSameScreen)")
        }

        // Auto-hidden bar on a DIFFERENT screen -> .fadeInPlace.
        XCTAssertEqual(
            SelfSettingsWindow.resolveMinimizeDestination(
                windowFrame: windowOnB,
                windowDisplayUUID: screenB,
                candidates: [
                    .init(displayUUID: screenA, screenFrame: screenFrameA, rendersSettingsChip: true,
                          isBarVisible: false, chipScreenRect: chipA, barTargetRect: barA)
                ]
            ),
            .fadeInPlace
        )

        // Window straddling A & B (primary attribution B, small overhang into A) while the sole bar
        // is pinned to A and auto-hidden -> must honor primary display B and fall back to .fadeInPlace.
        let straddlingWindowAttributedToB = CGRect(x: 1860, y: 300, width: 520, height: 480)
        XCTAssertTrue(screenFrameA.intersects(straddlingWindowAttributedToB))
        XCTAssertEqual(
            SelfSettingsWindow.resolveMinimizeDestination(
                windowFrame: straddlingWindowAttributedToB,
                windowDisplayUUID: screenB,
                candidates: [
                    .init(displayUUID: screenA, screenFrame: screenFrameA, rendersSettingsChip: true,
                          isBarVisible: false, chipScreenRect: chipA, barTargetRect: barA)
                ]
            ),
            .fadeInPlace
        )

        // UUID-less fallback also uses window center rather than edge intersection.
        XCTAssertEqual(
            SelfSettingsWindow.resolveMinimizeDestination(
                windowFrame: straddlingWindowAttributedToB,
                windowDisplayUUID: nil,
                candidates: [
                    .init(displayUUID: screenA, screenFrame: screenFrameA, rendersSettingsChip: true,
                          isBarVisible: false, chipScreenRect: chipA, barTargetRect: barA)
                ]
            ),
            .fadeInPlace
        )

        // Reduce Motion always chooses .fadeInPlace.
        XCTAssertEqual(
            SelfSettingsWindow.resolveMinimizeDestination(
                windowFrame: windowOnA,
                windowDisplayUUID: screenA,
                candidates: mirroredCandidates,
                reduceMotion: true
            ),
            .fadeInPlace
        )
    }

    // MARK: - 12. Mid-restore cross-display move presentation & local overlay panel bounds

    func testDisplayMovePresentationAndLocalOverlayPanelBounds() {
        // Mid-restore drop preserves keyboard focus unless the user switched away.
        XCTAssertEqual(
            SelfSettingsWindow.displayMovePresentation(
                wasRestoring: true,
                restoreShouldActivate: true,
                isWindowVisible: false
            ),
            .activateAndFocus
        )
        XCTAssertEqual(
            SelfSettingsWindow.displayMovePresentation(
                wasRestoring: true,
                restoreShouldActivate: false,
                isWindowVisible: false
            ),
            .orderFrontOnly
        )
        // Normal visible cross-display move never steals focus.
        XCTAssertEqual(
            SelfSettingsWindow.displayMovePresentation(
                wasRestoring: false,
                restoreShouldActivate: true,
                isWindowVisible: true
            ),
            .noChange
        )
        XCTAssertEqual(
            SelfSettingsWindow.displayMovePresentation(
                wasRestoring: false,
                restoreShouldActivate: true,
                isWindowVisible: false
            ),
            .orderFrontOnly
        )

        // Local overlay panel covers window -> chip + shadow bleed without covering the full screen.
        let screenFrameA = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let screenFrameB = CGRect(x: 1920, y: 0, width: 1440, height: 900)
        let screenFrameC = CGRect(x: 3360, y: 0, width: 1440, height: 900)
        let windowOnA = CGRect(x: 700, y: 300, width: 520, height: 480)
        let chipOnA = CGRect(x: 940, y: 15, width: 40, height: 40)
        let singleScreenFlight = SelfSettingsWindow.MinimizeFlight.forMinimize(
            windowFrame: windowOnA,
            destination: .chip(rect: chipOnA, screenFrame: screenFrameA)
        )
        let panelA = SelfSettingsWindow.overlayPanelFrame(
            snapshotSize: windowOnA.size,
            flight: singleScreenFlight,
            screenFrame: screenFrameA
        )
        guard let panelA else {
            XCTFail("Expected non-nil local panel frame on screen A")
            return
        }
        XCTAssertTrue(screenFrameA.contains(panelA))
        XCTAssertNotEqual(panelA, screenFrameA)
        XCTAssertLessThan(panelA.width, screenFrameA.width)
        XCTAssertLessThan(panelA.height, screenFrameA.height)
        XCTAssertTrue(panelA.contains(windowOnA))
        XCTAssertTrue(panelA.contains(chipOnA))
        // Unrelated top-left corner of the screen remains uncovered.
        XCTAssertFalse(panelA.contains(CGPoint(x: 40, y: 1040)))
        XCTAssertNil(
            SelfSettingsWindow.overlayPanelFrame(
                snapshotSize: windowOnA.size,
                flight: singleScreenFlight,
                screenFrame: screenFrameB
            )
        )
        // A second display directly below screen A must not receive a stray overlay panel from
        // the tiny chip-end shadow bleed.
        let screenBelowA = CGRect(x: 0, y: -900, width: 1440, height: 900)
        XCTAssertNil(
            SelfSettingsWindow.overlayPanelFrame(
                snapshotSize: windowOnA.size,
                flight: singleScreenFlight,
                screenFrame: screenBelowA
            )
        )

        // Cross-display flight produces localized clipped panels on A and B, and nil on C.
        let chipOnB = CGRect(x: 2600, y: 15, width: 40, height: 40)
        let crossDisplayFlight = SelfSettingsWindow.MinimizeFlight.forMinimize(
            windowFrame: windowOnA,
            destination: .chip(rect: chipOnB, screenFrame: screenFrameB)
        )
        let crossPanelA = SelfSettingsWindow.overlayPanelFrame(
            snapshotSize: windowOnA.size,
            flight: crossDisplayFlight,
            screenFrame: screenFrameA
        )
        let crossPanelB = SelfSettingsWindow.overlayPanelFrame(
            snapshotSize: windowOnA.size,
            flight: crossDisplayFlight,
            screenFrame: screenFrameB
        )
        XCTAssertNotNil(crossPanelA)
        XCTAssertNotNil(crossPanelB)
        if let crossPanelA {
            XCTAssertTrue(screenFrameA.contains(crossPanelA))
            XCTAssertLessThan(crossPanelA.height, screenFrameA.height)
        }
        if let crossPanelB {
            XCTAssertTrue(screenFrameB.contains(crossPanelB))
            XCTAssertLessThan(crossPanelB.height, screenFrameB.height)
        }
        XCTAssertNil(
            SelfSettingsWindow.overlayPanelFrame(
                snapshotSize: windowOnA.size,
                flight: crossDisplayFlight,
                screenFrame: screenFrameC
            )
        )
    }

    // MARK: - 10. Custom minimize flight geometry, curves & mid-flight interruption

    func testMinimizeFlightAndMidFlightReversal() {
        let screenFrame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let windowFrame = CGRect(x: 400, y: 300, width: 520, height: 480)
        let wideChip = CGRect(x: 900, y: 15, width: 140, height: 40)
        let destination = SelfSettingsWindow.MinimizeDestination.chip(rect: wideChip, screenFrame: screenFrame)

        let minFlight = SelfSettingsWindow.MinimizeFlight.forMinimize(
            windowFrame: windowFrame,
            destination: destination
        )
        XCTAssertEqual(minFlight.direction, .minimize)
        XCTAssertEqual(minFlight.startPose.center.x, windowFrame.midX, accuracy: 0.001)
        XCTAssertEqual(minFlight.startPose.center.y, windowFrame.midY, accuracy: 0.001)
        XCTAssertEqual(minFlight.startPose.scale, 1.0, accuracy: 0.001)
        XCTAssertEqual(minFlight.startPose.opacity, 1.0, accuracy: 0.001)
        XCTAssertEqual(minFlight.endPose.center.x, wideChip.midX, accuracy: 0.001)
        XCTAssertEqual(minFlight.endPose.center.y, wideChip.midY, accuracy: 0.001)
        // Uniform scale uses min(140/520, 40/480) = 40/480 ≈ 0.0833 (preserves aspect ratio).
        XCTAssertEqual(minFlight.endPose.scale, 40.0 / 480.0, accuracy: 0.001)
        XCTAssertEqual(minFlight.endPose.opacity, 0.0, accuracy: 0.001)

        // Early in minimize, opacity stays solid (1.0); near end it fades toward 0.
        let earlyPose = minFlight.pose(atElapsed: minFlight.duration * 0.4)
        XCTAssertEqual(earlyPose.opacity, 1.0, accuracy: 0.001)
        XCTAssertLessThan(earlyPose.scale, 1.0)
        XCTAssertGreaterThan(earlyPose.scale, minFlight.endPose.scale)

        let latePose = minFlight.pose(atElapsed: minFlight.duration * 0.8)
        XCTAssertLessThan(latePose.opacity, 0.6)
        XCTAssertGreaterThan(latePose.opacity, 0.0)

        // Mid-minimize interruption reverses from the exact mid-flight pose with shortened duration.
        let interruptedRestore = SelfSettingsWindow.MinimizeFlight.forRestore(
            windowFrame: windowFrame,
            origin: destination,
            interruptedPose: earlyPose
        )
        XCTAssertEqual(interruptedRestore.direction, .restore)
        XCTAssertEqual(interruptedRestore.startPose, earlyPose)
        XCTAssertEqual(interruptedRestore.endPose.center.x, windowFrame.midX, accuracy: 0.001)
        XCTAssertEqual(interruptedRestore.endPose.center.y, windowFrame.midY, accuracy: 0.001)
        XCTAssertEqual(interruptedRestore.endPose.scale, 1.0, accuracy: 0.001)
        XCTAssertEqual(interruptedRestore.endPose.opacity, 1.0, accuracy: 0.001)
        XCTAssertLessThan(interruptedRestore.duration, SelfSettingsWindow.MinimizeFlight.baseDuration)
        XCTAssertGreaterThanOrEqual(
            interruptedRestore.duration,
            SelfSettingsWindow.MinimizeFlight.baseDuration * SelfSettingsWindow.MinimizeFlight.minInterruptedFraction - 0.001
        )

        // Mid-restore interruption reverses back toward the chip from the live pose.
        let midRestorePose = interruptedRestore.pose(atElapsed: interruptedRestore.duration * 0.5)
        let reMinimize = SelfSettingsWindow.MinimizeFlight.forMinimize(
            windowFrame: windowFrame,
            destination: destination,
            interruptedPose: midRestorePose
        )
        XCTAssertEqual(reMinimize.direction, .minimize)
        XCTAssertEqual(reMinimize.startPose, midRestorePose)
        XCTAssertEqual(reMinimize.endPose.center.x, wideChip.midX, accuracy: 0.001)
        XCTAssertEqual(reMinimize.endPose.opacity, 0.0, accuracy: 0.001)

        // Cubic bezier endpoints & monotonicity.
        for curve in [SelfSettingsWindow.MinimizeCubicBezier.minimize, .restore, .fade] {
            XCTAssertEqual(curve.evaluate(0), 0, accuracy: 1e-5)
            XCTAssertEqual(curve.evaluate(1), 1, accuracy: 1e-5)
            var prev: CGFloat = 0
            for step in 1...10 {
                let val = curve.evaluate(CGFloat(step) / 10.0)
                XCTAssertGreaterThanOrEqual(val, prev - 1e-5)
                prev = val
            }
        }
    }

    // MARK: - 11. ⌘M key-equivalent matching

    func testMinimizeKeyEquivalentMatching() {
        XCTAssertTrue(SelfSettingsWindow.isMinimizeKeyEquivalent(charactersIgnoringModifiers: "m", modifierFlags: [.command]))
        XCTAssertTrue(SelfSettingsWindow.isMinimizeKeyEquivalent(charactersIgnoringModifiers: "M", modifierFlags: [.command, .capsLock]))
        XCTAssertFalse(SelfSettingsWindow.isMinimizeKeyEquivalent(charactersIgnoringModifiers: "m", modifierFlags: [.command, .shift]))
        XCTAssertFalse(SelfSettingsWindow.isMinimizeKeyEquivalent(charactersIgnoringModifiers: "m", modifierFlags: [.command, .option]))
        XCTAssertFalse(SelfSettingsWindow.isMinimizeKeyEquivalent(charactersIgnoringModifiers: "m", modifierFlags: [.command, .control]))
        XCTAssertFalse(SelfSettingsWindow.isMinimizeKeyEquivalent(charactersIgnoringModifiers: "m", modifierFlags: []))
        XCTAssertFalse(SelfSettingsWindow.isMinimizeKeyEquivalent(charactersIgnoringModifiers: "w", modifierFlags: [.command]))
        XCTAssertFalse(SelfSettingsWindow.isMinimizeKeyEquivalent(charactersIgnoringModifiers: nil, modifierFlags: [.command]))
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
