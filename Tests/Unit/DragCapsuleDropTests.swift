import AppKit
import Combine
import XCTest

final class DragCapsuleDropTests: XCTestCase {
    private let ids = (0..<8).map { "app-\($0)" }

    fileprivate static func geometry(scale: CGFloat = 1) -> DragCapsuleDrop.Geometry {
        let rect = CGRect(x: 200, y: 100, width: 54 * scale, height: 54 * scale)
        return .init(visibleRect: rect, hitRect: rect,
                     screenRect: CGRect(x: 0, y: 0, width: 1000, height: 1000), scale: scale)
    }

    private func decide(_ id: String = "app-0", cell: Int = 3, page: Int = 0,
                        visible: [String]? = nil, members: [String]? = nil,
                        scale: CGFloat = 1) -> DragCapsuleDrop.Result {
        let geometry = Self.geometry(scale: scale)
        let point = cell == 3 ? CGPoint(x: geometry.miniRect.midX, y: geometry.miniRect.midY)
            : CGPoint(x: geometry.iconRect(slot: cell).midX, y: geometry.iconRect(slot: cell).midY)
        return DragCapsuleDrop.resolve(id: id, point: point,
            input: .init(members: members ?? visible ?? ids, visible: visible ?? ids, page: page, geometry: geometry))
    }

    func testAllFourCells() {
        XCTAssertEqual(decide(cell: 0).action, .returnToSource)
        XCTAssertEqual(decide(cell: 1).action, .swap("app-1"))
        XCTAssertEqual(decide(cell: 2).action, .swap("app-2"))
        XCTAssertEqual(decide(cell: 3).action, .endHidden)
    }

    func testEightAppsOnFirstAndSecondPage() {
        XCTAssertEqual(decide().action, .endHidden)
        let second = decide("app-3", page: 1)
        XCTAssertEqual(second.action, .endVisible)
        XCTAssertEqual(second.targetSlot, 4)
        XCTAssertEqual(second.toScale, 8.5 / 21, accuracy: 0.0001)
        XCTAssertEqual(second.toOpacity, 1)
    }

    func testFourThroughSevenAppsEndInTheCorrectMiniSlot() {
        for count in 4...7 {
            let result = decide(visible: Array(ids.prefix(count)))
            XCTAssertEqual(result.action, .endVisible)
            XCTAssertEqual(result.targetSlot, count - 1)
            XCTAssertEqual(result.visible.last, "app-0")
        }
    }

    func testEmptyMiniGridAlwaysBounces() {
        for count in 1...3 {
            XCTAssertEqual(decide(visible: Array(ids.prefix(count))).action, .returnToSource)
        }
        XCTAssertEqual(decide("app-6", page: 2).action, .returnToSource)
        XCTAssertEqual(decide("app-7", cell: 2, page: 2).action, .returnToSource)
    }

    func testRightAndBottomToleranceAtEveryHeight() {
        for height in [32.0, 54, 80, 120] {
            let g = Self.geometry(scale: height / 54)
            let input = DragCapsuleDrop.Input(members: ids, visible: ids, page: 0, geometry: g)
            let point = CGPoint(x: g.hitRect.maxX + 7 * g.scale, y: g.hitRect.minY - 7 * g.scale)
            XCTAssertEqual(DragCapsuleDrop.resolve(id: ids[0], point: point, input: input).action, .endHidden)
            let tooFar = CGPoint(x: g.hitRect.maxX + 9 * g.scale, y: point.y)
            XCTAssertEqual(DragCapsuleDrop.resolve(id: ids[0], point: tooFar, input: input).action, .returnToSource)
            XCTAssertEqual(decide(cell: 1, scale: height / 54).targetRect!.width, 21 * height / 54, accuracy: 0.0001)
        }
    }

    func testOffCapsuleAndOtherScreenBounce() {
        let g = Self.geometry()
        let input = DragCapsuleDrop.Input(members: ids, visible: ids, page: 0, geometry: g)
        for point in [CGPoint(x: 50, y: 110), CGPoint(x: 1500, y: 110), CGPoint(x: 200, y: 400)] {
            XCTAssertEqual(DragCapsuleDrop.resolve(id: ids[0], point: point, input: input).action, .returnToSource)
        }
        let barEdge = CGPoint(x: g.visibleRect.minX - 8, y: g.iconRect(slot: 2).midY)
        XCTAssertEqual(DragCapsuleDrop.resolve(id: ids[1], point: barEdge, input: input).action, .returnToSource)
    }

    func testInvalidSourceAndTargetDoNotWrite() {
        XCTAssertEqual(decide(visible: Array(ids.dropFirst())).action, .cancel)
        XCTAssertEqual(decide(page: 1).action, .cancel)
        XCTAssertEqual(decide(members: Array(ids.dropFirst())).action, .cancel)
        let missingTarget = decide(cell: 1, members: ids.filter { $0 != "app-1" })
        XCTAssertEqual(missingTarget.action, .returnToSource)
        XCTAssertFalse(missingTarget.changesOrder)
    }

    func testTargetMovedToAnotherCellBouncesAndSourceMovedToAnotherPageCancels() {
        var changed = ids
        changed.swapAt(1, 2)
        XCTAssertEqual(decide(cell: 1, members: changed).action, .returnToSource)
        changed.swapAt(0, 4)
        XCTAssertEqual(decide(cell: 1, members: changed).action, .cancel)
    }

    func testReturnUsesCurrentSlotAfterSwap() {
        var visible = ids
        visible.swapAt(0, 2)
        let result = decide(cell: 2, visible: visible)
        XCTAssertEqual(result.action, .returnToSource)
        XCTAssertEqual(result.targetSlot, 2)
    }

    func testSwapAndEndPreserveHiddenMembers() {
        let full = [ids[0], "hidden-a", ids[1], ids[2], "hidden-b"] + Array(ids.dropFirst(3))
        let swap = decide(cell: 2, members: full)
        XCTAssertEqual(swap.order, [ids[2], "hidden-a", ids[1], ids[0], "hidden-b"] + Array(ids.dropFirst(3)))
        let end = decide(members: full)
        XCTAssertEqual(end.order, Array(full.dropFirst()) + [ids[0]])
        XCTAssertEqual(end.order.filter { $0.hasPrefix("hidden") }, ["hidden-a", "hidden-b"])
    }

    func testEveryBeginGate() {
        func can(_ cell: Int = 0, _ app: Bool = true, _ mode: Bool = false,
                 _ open: Bool = false, _ launch: Bool = false, _ rest: Bool = true) -> Bool {
            DragCapsuleDrop.canBegin(cell: cell, hasApp: app, alwaysOpensDrawer: mode,
                                     drawerOpen: open, launching: launch, resting: rest)
        }
        XCTAssertTrue(can())
        XCTAssertFalse(can(3))
        XCTAssertFalse(can(-1))
        XCTAssertFalse(can(0, false))
        XCTAssertFalse(can(0, true, true))
        XCTAssertFalse(can(0, true, false, true))
        XCTAssertFalse(can(0, true, false, false, true))
        XCTAssertFalse(can(0, true, false, false, false, false))
    }

    func testScaleOnlyFlightAndRetargetKeepMiniSize() throws {
        let result = decide(visible: Array(ids.prefix(5)))
        let rect = try XCTUnwrap(result.targetRect)
        let panel = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let center = CGPoint(x: rect.midX, y: panel.maxY - rect.midY)
        let flight = try XCTUnwrap(DragCapsuleDrop.flight(from: center, fromScale: 1, result: result, panelFrame: panel))
        XCTAssertTrue(flight.isStationary)
        XCTAssertNotEqual(flight.toScale, flight.fromScale)
        XCTAssertEqual(flight.toScale, 8.5 / 21, accuracy: 0.0001)
        let slid = flight.sliding(to: CGPoint(x: center.x + 20, y: center.y), toScale: result.toScale)
        XCTAssertEqual(slid.toScale, flight.toScale)
        XCTAssertEqual(slid.toOpacity, 1)
        XCTAssertEqual(result.rect(in: Self.geometry(scale: 2))?.width, 17)
        XCTAssertEqual(decide().toOpacity, 0)
    }

    func testPhysicalPressIsConsumedUntilNextDown() {
        var press = DragCapsulePress()
        press.begin()
        XCTAssertFalse(press.hasDragged)
        press.consume()
        XCTAssertTrue(press.hasDragged)
        press.begin()
        XCTAssertFalse(press.hasDragged)
    }
}

@MainActor
final class CapsuleDragIntegrationTests: XCTestCase {
    private var controller: DragController!
    private var order: DrawerOrderStore!
    private var drawer: DrawerStore!
    private var kept: KeptAppStore!
    private var defaults: UserDefaults!
    private var members: [String] = []
    private var paused = false
    private var endings = 0
    private var geometry = DragCapsuleDropTests.geometry()

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        let suite = "capsule-drag-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        order = DrawerOrderStore(defaults: defaults)
        drawer = DrawerStore(defaults: defaults)
        kept = KeptAppStore(defaults: defaults)
        let messaging = MessagingAppStore(defaults: defaults)
        controller = DragController(drawerStore: drawer, messagingStore: messaging,
            membershipController: AppMembershipController(keptAppStore: kept, drawerStore: drawer, messagingStore: messaging),
            dropZonesProvider: { _ in [CGRect(x: 0, y: 0, width: 1000, height: 1000)] },
            screensProvider: { NSScreen.screens }, stashTargetProvider: { CGRect(x: 800, y: 600, width: 54, height: 54) })
        members = (0..<5).map { "app-\($0)" }
        members.forEach(drawer.add)
        order.sync(members: members)
        paused = false
        endings = 0
        geometry = DragCapsuleDropTests.geometry()
    }

    override func tearDown() {
        controller.cancelDrag()
        controller.closeCarrierSurfaces()
        super.tearDown()
    }

    private func begin(surface: String = "A", at point: CGPoint? = nil) {
        let slot = geometry.iconRect(slot: 0)
        let context = CGContext(data: nil, width: 21, height: 21, bitsPerComponent: 8, bytesPerRow: 84,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let snapshot = CarrierSnapshot(image: context.makeImage()!, size: CGSize(width: 21, height: 21),
                                       contentSize: CGSize(width: 21, height: 21), scale: 1)
        controller.beginDrag(payload: .init(source: .capsule, id: "app-0", bundleID: "app-0", item: nil,
                                             visualKind: .drawerIcon, canExternalDrop: false, capsuleSurfaceID: surface),
            capsuleSession: .init(surfaceID: surface, input: { [unowned self] in
                .init(members: self.order.reconciled(members: self.members),
                      visible: self.order.reconciled(members: self.members), page: 0, geometry: self.geometry)
            }, began: { self.paused = true }, commit: { self.order.applyCapsuleDrop($0) },
                ended: { self.paused = false; self.endings += 1 }),
            startScreenLocation: point ?? CGPoint(x: slot.midX, y: slot.midY), grabOffset: .zero,
            sourceScreenRect: slot, pose: .resting, snapshot: snapshot)
    }

    private func release(cell: Int) {
        let rect = cell == 3 ? geometry.miniRect : geometry.iconRect(slot: cell)
        controller.updateLocationForTesting(CGPoint(x: rect.midX - 5, y: rect.midY))
        controller.endDrag()
    }

    func testCapsuleDoesNotStashConvertEnableKeepOrClaimStrip() {
        begin()
        XCTAssertTrue(paused)
        XCTAssertFalse(controller.isOverStashZone)
        XCTAssertFalse(controller.isOverDropZone)
        XCTAssertEqual(controller.carriedScale, DragLandingPlan.carriedScale)
        XCTAssertNil(controller.activeStripSurfaceID)
        controller.noteStripLeft(surfaceID: "A")
        XCTAssertFalse(controller.stripSlotCollapsed)
        controller.convertDrawerToStrip()
        controller.convertStripToDrawer()
        controller.convertMessagingToDrawer()
        XCTAssertNil(controller.conversion)
        release(cell: 1)
        XCTAssertEqual(order.order, ["app-1", "app-0", "app-2", "app-3", "app-4"])
        XCTAssertFalse(kept.contains("app-0"))
        XCTAssertTrue(drawer.contains("app-0"))
    }

    func testLandingCancelAndFlightlessCleanup() throws {
        begin()
        release(cell: 1)
        let landing = try XCTUnwrap(controller.landing)
        XCTAssertTrue(paused)
        XCTAssertEqual(controller.activeCapsuleSurfaceID, "A")
        controller.finishLanding(token: landing.token)
        XCTAssertNil(controller.activeCapsuleSurfaceID)
        XCTAssertFalse(paused)
        XCTAssertEqual(endings, 1)
        controller.cancelDrag()
        XCTAssertEqual(endings, 1)
        begin()
        controller.cancelDrag()
        XCTAssertNil(controller.activeCapsuleSurfaceID)
        XCTAssertFalse(paused)
        controller.capsuleLandingEnabled = { false }
        begin()
        release(cell: 3)
        XCTAssertEqual(order.order.last, "app-0")
        XCTAssertNil(controller.landing)
        XCTAssertNil(controller.activeCapsuleSurfaceID)
        XCTAssertFalse(paused)
    }

    func testAbortFlightAndSourceDisappearanceDoNotLeaveAClaim() {
        begin()
        release(cell: 1)
        controller.abortLanding()
        XCTAssertNil(controller.activeCapsuleSurfaceID)
        XCTAssertFalse(paused)
        let committed = order.order
        begin()
        members.removeAll { $0 == "app-0" }
        release(cell: 3)
        XCTAssertEqual(order.order, committed)
        XCTAssertNil(controller.landing)
        XCTAssertNil(controller.activeCapsuleSurfaceID)
        XCTAssertFalse(paused)
    }

    func testSwapPersistsWithHiddenPlacementsAndUnsyncedNewcomer() {
        let hiddenOrder = ["app-0", "hidden-a", "app-1", "app-2", "hidden-b", "new"]
        let input = DragCapsuleDrop.Input(members: order.reconciled(members: hiddenOrder),
            visible: ["app-0", "app-1", "app-2", "new"], page: 0, geometry: geometry)
        let target = geometry.iconRect(slot: 2)
        let result = DragCapsuleDrop.resolve(id: "app-0", point: CGPoint(x: target.midX, y: target.midY), input: input)
        order.applyCapsuleDrop(result)
        XCTAssertEqual(order.order, ["app-2", "app-1", "app-0", "hidden-a", "hidden-b", "new"])
        XCTAssertEqual(DrawerOrderStore(defaults: defaults).order, order.order)
    }

    func testUnsyncedNewMembersPersistWithFullHiddenOrder() {
        members.insert("hidden", at: 1)
        members.append("new")
        begin()
        release(cell: 3)
        XCTAssertEqual(order.order.last, "app-0")
        XCTAssertTrue(order.order.contains("new"))
        XCTAssertTrue(order.order.contains("hidden"))
        XCTAssertEqual(DrawerOrderStore(defaults: defaults).order, order.order)
    }

    func testOriginHideCancelsBeforeReleaseAndCompletesAfterRelease() {
        begin()
        controller.capsuleSurfaceWillHide("B")
        XCTAssertNotNil(controller.draggingPayload)
        controller.capsuleSurfaceWillHide("A")
        XCTAssertEqual(order.order.first, "app-0")
        XCTAssertNil(controller.draggingPayload)
        XCTAssertFalse(paused)
        begin()
        release(cell: 1)
        let committed = order.order
        controller.capsuleSurfaceWillHide("A")
        XCTAssertNil(controller.landing)
        XCTAssertNil(controller.activeCapsuleSurfaceID)
        XCTAssertFalse(paused)
        XCTAssertEqual(order.order, committed)
    }

    func testScrollCompletionPreservesCommitAndClearsClaim() {
        begin()
        release(cell: 1)
        controller.completeCapsuleLanding(surfaceID: "B")
        XCTAssertNotNil(controller.landing)
        controller.completeCapsuleLanding(surfaceID: "A")
        XCTAssertNil(controller.landing)
        XCTAssertEqual(order.order.first, "app-1")
        XCTAssertNil(controller.activeCapsuleSurfaceID)
        XCTAssertFalse(paused)
    }

    func testMiniLandingRetargetDoesNotBecomeFullSizeOrUseStashProvider() throws {
        begin()
        release(cell: 3)
        let before = try XCTUnwrap(controller.landing)
        XCTAssertEqual(before.flight.toScale, 8.5 / 21, accuracy: 0.0001)
        geometry = .init(visibleRect: geometry.visibleRect.offsetBy(dx: 30, dy: 0),
                         hitRect: geometry.hitRect.offsetBy(dx: 30, dy: 0), screenRect: geometry.screenRect, scale: 1)
        controller.capsuleGeometryChanged(surfaceID: "B")
        XCTAssertEqual(controller.landing?.flight.to, before.flight.to)
        controller.capsuleGeometryChanged(surfaceID: "A")
        XCTAssertEqual(controller.landing?.flight.to.x, before.flight.to.x + 30)
        XCTAssertEqual(controller.landing?.flight.toScale, before.flight.toScale)
        XCTAssertFalse(controller.regrabLanding(at: .zero, requireHit: false))
    }

    func testSameAppOnOtherSurfaceDoesNotRegrabPreviousFlight() {
        begin()
        release(cell: 1)
        begin(surface: "B")
        XCTAssertEqual(controller.draggingPayload?.capsuleSurfaceID, "B")
        XCTAssertEqual(controller.activeCapsuleSurfaceID, "B")
        XCTAssertEqual(endings, 1)
    }

    func testSameIDFromAnotherSourceStartsANewDrag() {
        begin()
        release(cell: 1)
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let snapshot = CarrierSnapshot(image: context.makeImage()!, size: CGSize(width: 1, height: 1),
                                       contentSize: CGSize(width: 1, height: 1), scale: 1)
        controller.beginDrag(payload: .init(source: .drawer, id: "app-0", bundleID: "app-0", item: nil,
                                             visualKind: .drawerIcon, canExternalDrop: false),
            startScreenLocation: CGPoint(x: 500, y: 500), grabOffset: .zero,
            sourceScreenRect: geometry.iconRect(slot: 0), pose: .resting, snapshot: snapshot)
        XCTAssertEqual(controller.draggingPayload?.source, .drawer)
        XCTAssertNil(controller.activeCapsuleSurfaceID)
        XCTAssertFalse(paused)
    }

    func testCandidateRequiresMatchingCapsuleSurface() {
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let snapshot = CarrierSnapshot(image: context.makeImage()!, size: CGSize(width: 1, height: 1),
                                       contentSize: CGSize(width: 1, height: 1), scale: 1)
        controller.prepareCandidate(payloadID: "app-0", source: .capsule, capsuleSurfaceID: "A",
                                    sourceScreenRect: geometry.iconRect(slot: 0), snapshot: snapshot)
        begin(surface: "B")
        XCTAssertFalse(controller.carrierArmed)
        controller.cancelDrag()
        controller.prepareCandidate(payloadID: "app-0", source: .capsule, capsuleSurfaceID: "B",
                                    sourceScreenRect: geometry.iconRect(slot: 0), snapshot: snapshot)
        begin(surface: "B")
        XCTAssertTrue(controller.carrierArmed)
    }

    func testRegrabClickAfterSourceDisappearsIsCancelled() {
        var clicks = 0
        let subscription = controller.carrierClicks.sink { _ in clicks += 1 }
        defer { subscription.cancel() }
        begin()
        release(cell: 1)
        let point = CGPoint(x: 230, y: 137)
        XCTAssertTrue(controller.regrabLanding(at: point, requireHit: false))
        members.removeAll { $0 == "app-0" }
        controller.endDrag()
        XCTAssertEqual(clicks, 0)
        XCTAssertNil(controller.activeCapsuleSurfaceID)
        XCTAssertFalse(paused)
    }

    func testCarrierClickKeepsOriginEvenWhenTailDoesNotFly() throws {
        var clicks: [DragPayload] = []
        let subscription = controller.carrierClicks.sink { clicks.append($0) }
        defer { subscription.cancel() }
        begin()
        controller.updateLocationForTesting(CGPoint(x: 400, y: 400))
        controller.endDrag()
        XCTAssertNotNil(controller.landing)
        let destination = geometry.iconRect(slot: 0)
        let point = CGPoint(x: destination.midX, y: destination.midY)
        XCTAssertTrue(controller.regrabLanding(at: point, requireHit: false))
        controller.updateLocationForTesting(point)
        controller.capsuleLandingEnabled = { false }
        controller.endDrag()
        controller.endDrag()
        XCTAssertNil(controller.landing)
        XCTAssertEqual(clicks.count, 1)
        XCTAssertEqual(clicks.first?.capsuleSurfaceID, "A")
        XCTAssertNil(controller.activeCapsuleSurfaceID)
    }
}

@MainActor
final class DrawerCapsulePagerDragTests: XCTestCase {
    private func runLoop(_ seconds: TimeInterval) {
        let until = Date(timeIntervalSinceNow: seconds)
        while Date() < until { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
    }

    func testPastHalfReleaseIsNotRestingEvenThoughClickGateIsOpen() {
        let pager = DrawerCapsulePager()
        pager.pointerAway = false
        pager.drag(points: -40, side: 54)
        XCTAssertFalse(pager.isResting)
        pager.endDrag(pageCount: 3)
        XCTAssertEqual(pager.page, 1)
        XCTAssertEqual(pager.drag, 0)
        XCTAssertFalse(pager.isTurning)
        XCTAssertFalse(pager.isResting)
        runLoop(0.7)
        XCTAssertTrue(pager.isResting)
    }

    func testLightPullWheelAndReflowAllBlockPickup() {
        let pager = DrawerCapsulePager()
        pager.pointerAway = false
        pager.drag(points: -1, side: 54)
        pager.endDrag(pageCount: 3)
        XCTAssertFalse(pager.isResting)
        pager.step(1, pageCount: 3)
        XCTAssertFalse(pager.isResting)
        pager.reflow(from: ["a", "b", "c", "d"])
        XCTAssertFalse(pager.reflowFrom.isEmpty)
        pager.finishReflow()
        XCTAssertTrue(pager.reflowFrom.isEmpty)
    }

    func testReturnHomePausesAndRestartsFromResume() {
        let pager = DrawerCapsulePager()
        pager.step(1, pageCount: 3)
        pager.returnPaused = true
        runLoop(3.1)
        XCTAssertEqual(pager.page, 1)
        pager.pointerAway = true
        pager.returnPaused = false
        runLoop(2.7)
        XCTAssertEqual(pager.page, 1)
        runLoop(0.5)
        XCTAssertEqual(pager.page, 0)
        XCTAssertFalse(pager.isResting)
    }
}
