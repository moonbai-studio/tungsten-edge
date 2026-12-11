import AppKit
import ApplicationServices
import XCTest

@MainActor
final class WindowParkingTests: XCTestCase {
    func testCornerAvoidsAnAdjacentDisplayAndSupportsNegativeCoordinates() throws {
        let source = WindowDisplayAttribution.Display(uuid: "left", cgFrame: CGRect(x: -1200, y: 0, width: 1200, height: 800))
        let right = WindowDisplayAttribution.Display(uuid: "right", cgFrame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let table = WindowDisplayAttribution.Table(displays: [source, right], primaryUUID: right.uuid)
        let window = CGRect(x: -1000, y: 130, width: 500, height: 350)
        let corner = try XCTUnwrap(ParkedWindow.corner(for: window, source: source, table: table))
        XCTAssertEqual(corner.size, window.size)
        XCTAssertEqual(corner.maxX, source.cgFrame.minX + 1)
        XCTAssertTrue(corner.intersection(right.cgFrame).isNull)
    }

    func testRestoreUsesRemainingDisplayWhenHomeDisplayIsDisconnected() throws {
        let original = CGRect(x: 1500, y: 100, width: 500, height: 300)
        let home = CGRect(x: 1400, y: 0, width: 1400, height: 900)
        let entry = ParkedWindow(pid: 1, windowID: 2, groupID: "a", processStartSeconds: 0,
                                 processStartMicroseconds: 0, originalFrame: original, displayUUID: "gone",
                                 displayFrame: home, visibleDisplayFrame: home, cornerFrame: .zero)
        let main = WindowDisplayAttribution.Display(uuid: "main", cgFrame: CGRect(x: 0, y: 0, width: 1100, height: 800))
        let table = WindowDisplayAttribution.Table(displays: [main], primaryUUID: main.uuid)
        let restored = try XCTUnwrap(entry.restoreFrame(in: table))
        XCTAssertTrue(main.cgFrame.contains(restored))
        XCTAssertEqual(restored.size, original.size)
    }

    /// AX accepts requests to a process's own windows without a system Accessibility grant.
    /// Keep those requests on the main thread, where AppKit services them synchronously.
    func testTaskbarClickParksOnlyTheChosenWindowAndRestoresIt() async throws {
        let app = NSApplication.shared
        if !app.isRunning { app.finishLaunching() }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        func makeWindow(offset: CGFloat) -> NSWindow {
            let rect = CGRect(x: screen.visibleFrame.minX + offset, y: screen.visibleFrame.midY, width: 200, height: 100)
            let window = NSWindow(contentRect: rect, styleMask: [.titled, .resizable, .miniaturizable],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.orderBack(nil)
            return window
        }
        let target = makeWindow(offset: 60)
        let sibling = makeWindow(offset: 300)
        defer { target.close(); sibling.close() }
        let original = target.frame
        let otherFrame = sibling.frame
        let table = DisplayIdentity.attributionTable()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = directory.appendingPathComponent("windows.plist")
        defer { try? FileManager.default.removeItem(at: directory) }

        let reader = AXWindowReader()
        let pid = getpid()
        var raw: CFTypeRef?
        let read = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString, &raw)
        XCTAssertEqual(read, .success)
        let windows = try XCTUnwrap(raw as? [AXUIElement])
        let resolve: (pid_t, CGWindowID) -> AXUIElement? = { targetPID, wid in
            guard targetPID == pid else { return nil }
            return windows.first { reader.cgWindowID(for: $0) == wid }
        }
        func record(_ window: NSWindow, _ status: WindowStatus) throws -> WindowRecord {
            let wid = CGWindowID(window.windowNumber)
            let element = try XCTUnwrap(resolve(pid, wid))
            let frame = try XCTUnwrap(reader.frame(of: element))
            return WindowRecord(id: .init(rawValue: "cgw-\(wid)"), appID: .init(rawValue: "fixture"),
                                pid: pid, bundleIdentifier: "fixture", title: "", bounds: frame,
                                status: status, cgWindowID: wid, isOnDesktop: true)
        }
        let a = try record(target, .active)
        let b = try record(sibling, .inactive)
        let snapshot = DockSnapshot(windows: [a.id: a, b.id: b], orderedWindowIDs: [a.id, b.id])
        let session = WindowParkingSession(file: file, resolve: resolve)
        let controller = WindowParkingController(session: session, queue: .main)
        let planner = LifecycleActionPlanner(isAppFrontmost: { _ in true })
        var activations = 0
        func click(_ id: WindowID, enabled: Bool = true) -> Bool {
            let shown = controller.projected(snapshot)
            let intent = UserIntent.toggle(id)
            return controller.handle(intent: intent, request: planner.plan(intent: intent, snapshot: shown),
                                     snapshot: shown, enabled: enabled, table: table) { activations += 1 }
        }

        XCTAssertFalse(click(a.id, enabled: false))
        XCTAssertFalse(click(b.id))
        XCTAssertFalse(controller.handle(intent: .minimize(a.id), request: .init(kind: .minimizeWindow, windowID: a.id),
                                         snapshot: snapshot, enabled: true, table: table, onRestore: {}))
        XCTAssertTrue(click(a.id))
        await settle()
        XCTAssertEqual(controller.projected(snapshot).windows[a.id]?.status, .hidden)
        let element = try XCTUnwrap(resolve(pid, CGWindowID(target.windowNumber)))
        let actual = try XCTUnwrap(reader.frame(of: element))
        XCTAssertTrue(ParkedWindow.isAtEdge(actual, in: table))
        XCTAssertFalse(target.isMiniaturized)
        XCTAssertTrue(sibling.isVisible)
        XCTAssertEqual(sibling.frame, otherFrame)
        XCTAssertEqual(controller.projected(snapshot).windows[b.id], b)

        XCTAssertTrue(click(a.id))
        await settle()
        XCTAssertEqual(activations, 1)
        XCTAssertEqual(target.frame, original)
        XCTAssertEqual(sibling.frame, otherFrame)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        // Two clicks in the same run-loop turn must finish visible.
        XCTAssertTrue(click(a.id))
        XCTAssertTrue(click(a.id))
        await settle()
        XCTAssertEqual(activations, 2)
        XCTAssertEqual(target.frame, original)

        // Switch-off/quit is queued after a move even if the AX write is still in flight.
        XCTAssertTrue(click(a.id))
        await withCheckedContinuation { done in
            controller.restoreAll(snapshot: snapshot, table: table) { done.resume() }
        }
        XCTAssertEqual(target.frame, original)
        XCTAssertFalse(controller.hasWork)

        // A manual move takes precedence over the old saved frame.
        XCTAssertTrue(click(a.id))
        await settle()
        let manual = CGPoint(x: original.minX + 25, y: original.minY)
        target.setFrameOrigin(manual)
        XCTAssertTrue(click(a.id))
        await settle()
        XCTAssertEqual(target.frame.origin, manual)
        target.setFrameOrigin(original.origin)

        // The original frame survives loss of the in-memory session.
        XCTAssertTrue(click(a.id))
        await settle()
        let recovered = WindowParkingSession(file: file, resolve: resolve)
        XCTAssertTrue(recovered.restore(ParkedWindow.key(for: a), current: nil, table: table))
        XCTAssertEqual(target.frame, original)
        XCTAssertEqual(sibling.frame, otherFrame)
    }

    func testMenuBarAndDockVisibilityChangesKeepTheSameScreenLayout() {
        let frame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        func table(_ screen: CGRect, visible: CGRect) -> WindowDisplayAttribution.Table {
            .init(displays: [.init(uuid: "main", cgFrame: screen, visibleCGFrame: visible)], primaryUUID: "main")
        }
        let before = table(frame, visible: frame)
        XCTAssertTrue(before.hasSameScreenFrames(as: table(frame, visible: frame.insetBy(dx: 0, dy: 30))))
        XCTAssertFalse(before.hasSameScreenFrames(as: table(frame.offsetBy(dx: 1440, dy: 0), visible: frame)))
    }

    func testBatchHidesVisibleWindowsAndRestoresThemIndependently() async throws {
        let app = NSApplication.shared
        if !app.isRunning { app.finishLaunching() }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let windows = (0..<7).map { i -> NSWindow in
            let rect = CGRect(x: screen.visibleFrame.minX + 50 + 26 * CGFloat(i),
                              y: screen.visibleFrame.midY, width: 190, height: 90)
            let window = NSWindow(contentRect: rect, styleMask: [.titled, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.animationBehavior = .none
            window.orderBack(nil)
            return window
        }
        defer { windows.forEach { $0.close() } }
        let first = windows[0], second = windows[1], late = windows[2], individual = windows[3]
        let minimized = windows[4], hidden = windows[5], newWindow = windows[6]
        let frames = windows.map(\.frame)
        let pid = getpid()
        let reader = AXWindowReader()
        var raw: CFTypeRef?
        let read = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString, &raw)
        XCTAssertEqual(read, .success)
        let elements = try XCTUnwrap(raw as? [AXUIElement])
        func wid(_ window: NSWindow) -> CGWindowID { CGWindowID(window.windowNumber) }
        let ownedIDs = Set(windows.map(wid))
        func record(_ i: Int, _ status: WindowStatus = .inactive) -> WindowRecord {
            let id = wid(windows[i])
            return WindowRecord(id: .init(rawValue: "test-\(id)"), appID: .init(rawValue: "fixture"),
                                pid: pid, bundleIdentifier: "fixture", title: "", bounds: nil,
                                status: status, cgWindowID: id, isOnDesktop: status == .active || status == .inactive)
        }
        minimized.miniaturize(nil)
        hidden.orderOut(nil)
        newWindow.orderOut(nil)
        // 'late' is visible before the tracker publishes it. Other test processes' windows must never be moved.
        let known = [record(0, .active), record(1), record(3, .active), record(4, .minimized), record(5, .hidden)]
        let snapshot = DockSnapshot(windows: Dictionary(uniqueKeysWithValues: known.map { ($0.id, $0) }),
                                    orderedWindowIDs: known.map(\.id))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var focused: CGWindowID?
        let session = WindowParkingSession(file: directory.appendingPathComponent("windows.plist"), resolve: { owner, id in
            guard owner == pid else { return nil }
            return elements.first { reader.cgWindowID(for: $0) == id }
        }, visibleWindows: { VisibleApplicationWindow.current().filter { ownedIDs.contains($0.id) } },
           focusedWindowID: { $0 == pid ? focused : nil })
        let controller = WindowParkingController(session: session, queue: .main)
        let table = DisplayIdentity.attributionTable()
        let solo = record(3, .active)
        XCTAssertTrue(controller.handle(intent: .toggle(solo.id), request: .init(kind: .minimizeWindow, windowID: solo.id),
                                        snapshot: snapshot, enabled: true, table: table, onRestore: {}))
        await settle()
        controller.toggleAllWindows(snapshot: snapshot, table: table)
        await settleGroup(controller)
        XCTAssertEqual(session.entries.values.filter { $0.origin == .batch }.count, 3)
        XCTAssertNotEqual(first.frame, frames[0])
        XCTAssertNotEqual(second.frame, frames[1])
        XCTAssertNotEqual(late.frame, frames[2])
        XCTAssertFalse(first.isMiniaturized)
        XCTAssertTrue(minimized.isMiniaturized)
        XCTAssertFalse(hidden.isVisible)

        // Opening a different app, or a new window in this app, must not expand the group.
        controller.applicationActivated(pid: pid + 1, snapshot: snapshot, table: table)
        newWindow.orderFrontRegardless()
        focused = wid(second)
        controller.applicationActivated(pid: pid, snapshot: snapshot, table: table)
        await settleGroup(controller)
        XCTAssertNotEqual(second.frame, frames[1])
        XCTAssertEqual(newWindow.frame, frames[6])
        newWindow.orderOut(nil)

        // A Dock / Command-Tab activation restores just the focused window of the selected app.
        focused = wid(first)
        controller.applicationActivated(pid: pid, snapshot: snapshot, table: table)
        await settleGroup(controller)
        XCTAssertEqual(first.frame, frames[0])
        XCTAssertNotEqual(second.frame, frames[1])
        XCTAssertNotEqual(late.frame, frames[2])
        first.setFrameOrigin(CGPoint(x: frames[0].minX + 12, y: frames[0].minY))
        let edited = first.frame

        // A taskbar click can also restore a window, even with the single-window preference off.
        let item = record(1)
        var restored = false
        XCTAssertTrue(controller.handle(intent: .toggle(item.id), request: .init(kind: .activateWindow, windowID: item.id),
                                        snapshot: controller.projected(snapshot), enabled: false, table: table) { restored = true })
        await settle()
        XCTAssertTrue(restored)
        XCTAssertEqual(second.frame, frames[1])
        XCTAssertNotEqual(late.frame, frames[2])
        controller.toggleAllWindows(snapshot: snapshot, table: table)
        await settleGroup(controller)
        XCTAssertEqual(late.frame, frames[2])
        XCTAssertEqual(first.frame, edited)
        XCTAssertNotEqual(individual.frame, frames[3])
        XCTAssertTrue(minimized.isMiniaturized)
        XCTAssertFalse(hidden.isVisible)
        XCTAssertFalse(controller.hasBatchWindows)

        // Two fast button presses restore the group once. A window hidden individually stays parked.
        controller.toggleAllWindows(snapshot: snapshot, table: table)
        controller.toggleAllWindows(snapshot: snapshot, table: table)
        await settleGroup(controller)
        XCTAssertFalse(controller.hasBatchWindows)
        XCTAssertEqual(first.frame, edited)
        XCTAssertEqual(late.frame, frames[2])
        XCTAssertNotEqual(individual.frame, frames[3])
        controller.toggleAllWindows(snapshot: snapshot, table: table)
        await settleGroup(controller)
        controller.restoreAll(snapshot: snapshot, table: table, origin: .individual)
        await settleGroup(controller)
        XCTAssertEqual(individual.frame, frames[3])
        XCTAssertNotEqual(first.frame, edited)
        controller.restoreAll(snapshot: snapshot, table: table, origin: .batch)
        await settleGroup(controller)
        XCTAssertEqual(first.frame, edited)
        XCTAssertFalse(controller.hasWork)
    }

    private func settleGroup(_ controller: WindowParkingController) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            @MainActor func waitUntilIdle() {
                if !controller.deferWhileChangingGroup(waitUntilIdle) { done.resume() }
            }
            waitUntilIdle()
        }
    }

    private func settle() async {
        await withCheckedContinuation { done in
            DispatchQueue.main.async { DispatchQueue.main.async { done.resume() } }
        }
    }
}
