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
        let alreadyOut = Set([minimized, hidden, newWindow].map(wid))
        await waitForWindow { alreadyOut.isDisjoint(with: VisibleApplicationWindow.current().map(\.id)) }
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
        await waitForWindow { VisibleApplicationWindow.current().contains { $0.id == wid(newWindow) } }
        focused = wid(second)
        controller.applicationActivated(pid: pid, snapshot: snapshot, table: table)
        await settleGroup(controller)
        XCTAssertNotEqual(second.frame, frames[1])
        XCTAssertEqual(newWindow.frame, frames[6])
        newWindow.orderOut(nil)

        // A Dock / Command-Tab activation restores just the focused window of the selected app.
        await waitForWindow { !VisibleApplicationWindow.current().contains { $0.id == wid(newWindow) } }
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
        XCTAssertNotEqual(first.frame, edited)
        XCTAssertNotEqual(second.frame, frames[1])
        XCTAssertNotEqual(late.frame, frames[2])
        controller.toggleAllWindows(snapshot: snapshot, table: table)
        await settleGroup(controller)
        XCTAssertNotEqual(late.frame, frames[2])
        XCTAssertEqual(first.frame, edited)
        XCTAssertEqual(second.frame, frames[1])
        XCTAssertNotEqual(individual.frame, frames[3])
        XCTAssertTrue(minimized.isMiniaturized)
        XCTAssertFalse(hidden.isVisible)
        controller.restoreAll(snapshot: snapshot, table: table, origin: .batch)
        await settleGroup(controller)
        XCTAssertEqual(late.frame, frames[2])
        XCTAssertFalse(controller.hasBatchWindows)

        // Two fast button presses restore the group once. A window hidden individually stays parked.
        func restoredWindowsAreOnScreen() -> Bool {
            let visible = VisibleApplicationWindow.current().filter { $0.pid == pid && !ParkedWindow.isAtEdge($0.bounds, in: table) }
            return Set([first, second, late].map(wid)).isSubset(of: Set(visible.map(\.id)))
        }
        await waitForWindow(restoredWindowsAreOnScreen)
        controller.toggleAllWindows(snapshot: snapshot, table: table)
        controller.toggleAllWindows(snapshot: snapshot, table: table)
        await settleGroup(controller)
        XCTAssertFalse(controller.hasBatchWindows)
        XCTAssertEqual(first.frame, edited)
        XCTAssertEqual(late.frame, frames[2])
        XCTAssertNotEqual(individual.frame, frames[3])
        await waitForWindow(restoredWindowsAreOnScreen)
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

    func testStatusItemPresentsOnlyItsWindowAfterIndividualAndBatchHide() async throws {
        let app = NSApplication.shared
        if !app.isRunning { app.finishLaunching() }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let windows = (0..<3).map { index -> NSWindow in
            let frame = CGRect(x: screen.visibleFrame.minX + 60 + CGFloat(index) * 115, y: screen.visibleFrame.midY,
                               width: 190, height: 110)
            let window = NSWindow(contentRect: frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.animationBehavior = .none
            window.orderFrontRegardless()
            return window
        }
        let statusItem = NSStatusBar.system.statusItem(withLength: 24)
        defer {
            NSStatusBar.system.removeStatusItem(statusItem)
            windows.forEach { $0.close() }
        }
        let button = try XCTUnwrap(statusItem.button)
        button.title = "◇"
        let first = windows[0], second = windows[1], third = windows[2]
        let frames = windows.map(\.frame)
        let pid = getpid()
        let ids = windows.map { CGWindowID($0.windowNumber) }
        let records = ids.map { id in
            WindowRecord(id: .init(rawValue: "fixture-\(id)"), appID: .init(rawValue: "fixture"), pid: pid,
                         bundleIdentifier: nil, title: "", bounds: nil, status: .active, cgWindowID: id, isOnDesktop: true)
        }
        let snapshot = DockSnapshot(windows: Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) }),
                                    orderedWindowIDs: records.map(\.id))
        let table = DisplayIdentity.attributionTable()
        let reader = AXWindowReader()
        let appElement = AXUIElementCreateApplication(pid)
        let visible = { VisibleApplicationWindow.current().filter { $0.pid == pid && ids.contains($0.id) } }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = WindowParkingSession(file: directory.appendingPathComponent("test.plist"), resolve: { owner, id in
            guard owner == pid, let elements = reader.copyAttributeValue(kAXWindowsAttribute as CFString, from: appElement)
                    as? [AXUIElement] else { return nil }
            return elements.first { reader.cgWindowID(for: $0) == id }
        }, visibleWindows: visible)
        let controller = WindowParkingController(session: session, queue: .main)
        let monitor = ParkedWindowPresentationMonitor(visibleWindows: visible)
        controller.didChange = { [weak controller] in monitor.watch(controller?.parkedWindowIDs ?? [:]) }
        monitor.onWindowPresented = { [weak controller] owner, id in
            controller?.windowPresented(pid: owner, id: id, table: table)
        }
        defer { monitor.watch([:]) }
        let record = records[0]
        XCTAssertTrue(controller.handle(intent: .toggle(record.id), request: .init(kind: .minimizeWindow, windowID: record.id),
                                        snapshot: snapshot, enabled: true, table: table, onRestore: {}))
        await settle()
        XCTAssertNotEqual(first.frame, frames[0])
        // This is the status item's own action. The controller receives no application-activation call.
        button.target = first
        button.action = #selector(NSWindow.makeKeyAndOrderFront(_:))
        button.performClick(nil)
        await waitForWindow { first.frame == frames[0] }
        XCTAssertEqual(windows.map(\.frame), frames)
        XCTAssertFalse(controller.hasWork)

        controller.toggleAllWindows(snapshot: snapshot, table: table)
        await settleGroup(controller)
        XCTAssertEqual(session.entries.count, 3)
        let buttonWindow = try XCTUnwrap(button.window)
        let rect = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let point = CGPoint(x: rect.midX, y: screen.frame.maxY - rect.midY)
        XCTAssertTrue(ParkedWindowPresentationMonitor.ownsStatusItem(at: point, pid: pid))
        // Some status items toggle isVisible. The first click orders the window out, giving its
        // sibling key status. Only the next click requests that the original window be shown.
        let toggle = StatusItemWindowToggle(window: first)
        defer { withExtendedLifetime(toggle) {} }
        button.target = toggle
        button.action = #selector(StatusItemWindowToggle.toggle(_:))
        monitor.mouseDown(at: point)
        button.performClick(nil)
        monitor.mouseUp(at: point)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(first.isVisible)
        XCTAssertNotEqual(second.frame, frames[1])
        XCTAssertNotEqual(third.frame, frames[2])
        button.performClick(nil)
        await waitForWindow { first.frame == frames[0] }
        XCTAssertEqual(first.frame, frames[0])
        XCTAssertNotEqual(second.frame, frames[1])
        XCTAssertNotEqual(third.frame, frames[2])

        let otherItem = CGPoint(x: screen.frame.minX + 5, y: point.y)
        XCTAssertFalse(ParkedWindowPresentationMonitor.ownsStatusItem(at: otherItem, pid: pid))
        // Moving a parked window to the front during a click on somebody else's item is insufficient.
        monitor.mouseDown(at: otherItem)
        second.orderFrontRegardless()
        monitor.mouseUp(at: otherItem)
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertNotEqual(second.frame, frames[1])
        // A menu-only click leaves the already-frontmost parked window alone.
        monitor.mouseDown(at: point)
        let menu = NSMenu()
        menu.addItem(withTitle: "Fixture", action: nil, keyEquivalent: "")
        statusItem.menu = menu
        let dismiss = Timer(timeInterval: 0.15, target: menu, selector: #selector(NSMenu.cancelTracking),
                            userInfo: nil, repeats: false)
        RunLoop.main.add(dismiss, forMode: .common)
        button.performClick(nil)
        dismiss.invalidate()
        statusItem.menu = nil
        monitor.mouseUp(at: point)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertNotEqual(second.frame, frames[1])
        XCTAssertNotEqual(third.frame, frames[2])

        // A direct status item can raise a window with no AX focus change at all.
        first.orderFrontRegardless()
        await waitForWindow { visible().first?.id == ids[0] }
        button.target = second
        button.action = #selector(NSWindow.orderFrontRegardless)
        monitor.mouseDown(at: point)
        button.performClick(nil)
        monitor.mouseUp(at: point)
        await waitForWindow { second.frame == frames[1] }
        XCTAssertEqual(second.frame, frames[1])
        XCTAssertNotEqual(third.frame, frames[2])
        XCTAssertTrue(controller.hasBatchWindows)
        controller.toggleAllWindows(snapshot: snapshot, table: table)
        await settleGroup(controller)
        XCTAssertNotEqual(first.frame, frames[0])
        XCTAssertNotEqual(second.frame, frames[1])
        XCTAssertNotEqual(third.frame, frames[2])
        controller.toggleAllWindows(snapshot: snapshot, table: table)
        await settleGroup(controller)
        XCTAssertEqual(first.frame, frames[0])
        XCTAssertEqual(second.frame, frames[1])
        XCTAssertNotEqual(third.frame, frames[2])
        controller.restoreAll(snapshot: snapshot, table: table, origin: .batch)
        await settleGroup(controller)
        XCTAssertEqual(windows.map(\.frame), frames)
        XCTAssertFalse(controller.hasWork)
    }

    func testShowDesktopHidesANewWindowAndOnlyUndoesThatHide() async throws {
        let app = NSApplication.shared
        if !app.isRunning { app.finishLaunching() }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        var owned = Set<CGWindowID>()
        func open(_ offset: CGFloat) -> NSWindow {
            let rect = CGRect(x: screen.visibleFrame.minX + offset, y: screen.visibleFrame.midY, width: 200, height: 105)
            let window = NSWindow(contentRect: rect, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.animationBehavior = .none
            window.makeKeyAndOrderFront(nil)
            owned.insert(CGWindowID(window.windowNumber))
            return window
        }
        let a = open(70), b = open(300)
        defer { a.close(); b.close() }
        let frameA = a.frame, frameB = b.frame
        let pid = getpid(), appElement = AXUIElementCreateApplication(pid)
        let reader = AXWindowReader()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let visible = { VisibleApplicationWindow.current().filter { $0.pid == pid && owned.contains($0.id) } }
        var canReadWindowList = true
        var unavailableID: CGWindowID?
        let session = WindowParkingSession(file: directory.appendingPathComponent("windows.plist"), resolve: { owner, wid in
            guard owner == pid, wid != unavailableID,
                  let elements = reader.copyAttributeValue(kAXWindowsAttribute as CFString, from: appElement)
                    as? [AXUIElement] else { return nil }
            return elements.first { reader.cgWindowID(for: $0) == wid }
        }, visibleWindows: { canReadWindowList ? visible() : nil })
        let table = DisplayIdentity.attributionTable()
        let controller = WindowParkingController(session: session, queue: .main)
        func click() async {
            // Newly opened windows can reach WindowServer before they appear in the taskbar.
            controller.toggleAllWindows(snapshot: .empty, table: table)
            await settleGroup(controller)
        }
        await waitForWindow { visible().count == 2 }
        await click()
        XCTAssertNotEqual(a.frame, frameA)
        XCTAssertNotEqual(b.frame, frameB)

        canReadWindowList = false
        await click()
        XCTAssertNotEqual(a.frame, frameA)
        XCTAssertNotEqual(b.frame, frameB)
        canReadWindowList = true
        let c = open(530), frameC = c.frame
        defer { c.close() }
        await waitForWindow { visible().contains { $0.id == CGWindowID(c.windowNumber) } }
        // Even while C's AX window is still loading, a Show Desktop click cannot bring A/B back.
        unavailableID = CGWindowID(c.windowNumber)
        await click()
        XCTAssertNotEqual(a.frame, frameA)
        XCTAssertNotEqual(b.frame, frameB)
        unavailableID = nil
        await click()
        XCTAssertNotEqual(a.frame, frameA)
        XCTAssertNotEqual(b.frame, frameB)
        XCTAssertNotEqual(c.frame, frameC)
        await click()
        XCTAssertEqual(c.frame, frameC)
        XCTAssertNotEqual(a.frame, frameA)
        XCTAssertNotEqual(b.frame, frameB)

        // Closing the last restored window must not make an older batch the next undo target.
        c.orderOut(nil)
        await waitForWindow { !visible().contains { $0.id == CGWindowID(c.windowNumber) } }
        await click()
        XCTAssertNotEqual(a.frame, frameA)
        XCTAssertNotEqual(b.frame, frameB)
        let id = WindowID(rawValue: "cgw-\(a.windowNumber)")
        let record = WindowRecord(id: id, appID: .init(rawValue: "fixture"), pid: pid, bundleIdentifier: nil,
                                  title: "", bounds: nil, status: .hidden, cgWindowID: CGWindowID(a.windowNumber))
        XCTAssertTrue(controller.restoreIfNeeded(record, table: table, then: {}))
        await settle()
        XCTAssertEqual(a.frame, frameA)
        XCTAssertNotEqual(b.frame, frameB)
        controller.restoreAll(snapshot: .empty, table: table, origin: .batch)
        await settleGroup(controller)
        XCTAssertEqual(b.frame, frameB)
        XCTAssertFalse(controller.hasWork)
    }

    func testOpeningFocusNotificationsCannotUndoALaterDesktopClick() async throws {
        let pid = pid_t.max
        let a: CGWindowID = 1, c: CGWindowID = 2
        let monitor = ParkedWindowPresentationMonitor {
            [a, c].map { VisibleApplicationWindow(pid: pid, id: $0, bounds: CGRect(x: 10, y: 10, width: 200, height: 100)) }
        }
        var restored: [CGWindowID] = []
        monitor.onWindowPresented = { _, id in restored.append(id) }
        monitor.watch([pid: [a]])
        defer { monitor.watch([:]) }

        // C opens, then the desktop click parks it between its focus and main-window notifications.
        monitor.notePresentation(pid: pid, id: c, created: true)
        monitor.notePresentation(pid: pid, id: c, created: false)
        monitor.desktopButtonPressed()
        monitor.watch([pid: [a, c]])
        monitor.notePresentation(pid: pid, id: c, created: false)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertTrue(restored.isEmpty)

        // A subsequent request from the owning app can still bring C back.
        monitor.notePresentation(pid: pid, id: c, created: false)
        await waitForWindow { !restored.isEmpty }
        XCTAssertEqual(restored, [c])
    }

    private func waitForWindow(_ predicate: () -> Bool) async {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while !predicate() && ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        await settle()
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

@MainActor
private final class StatusItemWindowToggle: NSObject {
    let window: NSWindow
    init(window: NSWindow) { self.window = window }

    @objc func toggle(_ sender: Any?) {
        if window.isVisible { window.orderOut(sender) }
        else { window.orderFront(sender) }
    }
}
