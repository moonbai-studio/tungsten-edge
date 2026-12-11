import AppKit
import ApplicationServices

/// Menu-bar apps can present a window without activating their process. Observe only owners
/// with parked windows, including accessory apps that have no taskbar inventory entry.
@MainActor
final class ParkedWindowPresentationMonitor {
    var onWindowPresented: ((pid_t, CGWindowID) -> Void)?
    private var parked: [pid_t: Set<CGWindowID>] = [:]
    private var observers: [pid_t: AppWindowObserver] = [:]
    private struct Presentation {
        let previouslyParked: Set<CGWindowID>
        var focused: CGWindowID?
        var created = Set<CGWindowID>()
    }
    private var presentations: [pid_t: Presentation] = [:]
    private struct Focus {
        let id: CGWindowID
        var acceptRepeatAfter: TimeInterval?
    }
    private var lastFocus: [pid_t: Focus] = [:]
    private var orderedIn: [pid_t: Set<CGWindowID>] = [:]
    private var mouseMonitor: Any?
    private let visibleWindows: () -> [VisibleApplicationWindow]
    private struct MenuClick {
        let point: CGPoint
        let front: CGWindowID?
        let parked: [pid_t: Set<CGWindowID>]
        let onScreen: Set<CGWindowID>
    }
    private var click: MenuClick?
    private var clickGeneration = 0
    private(set) var desktopClickGeneration = 0

    init(visibleWindows: @escaping () -> [VisibleApplicationWindow] = VisibleApplicationWindow.current) {
        self.visibleWindows = visibleWindows
    }

    deinit {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
    }

    func desktopButtonPressed() {
        desktopClickGeneration &+= 1
        presentations.removeAll()
        click = nil
        clickGeneration &+= 1
    }

    func watch(_ windows: [pid_t: Set<CGWindowID>]) {
        guard windows != parked else { return }
        for (pid, focus) in lastFocus where windows[pid]?.contains(focus.id) == true && parked[pid]?.contains(focus.id) != true {
            // Focus and main-window notifications for a newly opened window can straddle a
            // Show Desktop click. Keep deduplicating that burst, then allow a later re-open.
            lastFocus[pid]?.acceptRepeatAfter = ProcessInfo.processInfo.systemUptime + 0.15
        }
        for (pid, ids) in windows where ids != parked[pid] {
            let newlyParked = ids.subtracting(parked[pid] ?? [])
            orderedIn[pid] = (orderedIn[pid] ?? []).intersection(ids).union(newlyParked)
        }
        parked = windows
        for pid in Set(observers.keys).subtracting(windows.keys) {
            observers.removeValue(forKey: pid)?.stop()
            presentations.removeValue(forKey: pid)
            lastFocus.removeValue(forKey: pid)
            orderedIn.removeValue(forKey: pid)
        }
        for pid in windows.keys where observers[pid] == nil {
            let observer = AppWindowObserver(pid: pid)
            observer.onWindowPresented = { [weak self] owner, id, created in
                self?.notePresentation(pid: owner, id: id, created: created)
            }
            observer.start()
            observers[pid] = observer
        }
        if windows.isEmpty {
            if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
            mouseMonitor = nil
            click = nil
            clickGeneration += 1
        } else if mouseMonitor == nil {
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                guard let point = event.cgEvent?.location else { return }
                if event.type == .leftMouseDown {
                    self?.mouseDown(at: point, controlClick: event.modifierFlags.contains(.control))
                } else {
                    self?.mouseUp(at: point)
                }
            }
        }
    }

    func notePresentation(pid: pid_t, id: CGWindowID, created: Bool) {
        // Ordering a window out can first give focus to a sibling. Collect the owner's
        // notifications from this action before deciding which window it actually showed.
        if !created, let focus = lastFocus[pid], focus.id == id {
            guard let after = focus.acceptRepeatAfter, ProcessInfo.processInfo.systemUptime >= after else { return }
        }
        let first = presentations[pid] == nil
        if first { presentations[pid] = Presentation(previouslyParked: parked[pid] ?? []) }
        if created {
            presentations[pid]?.created.insert(id)
        } else {
            lastFocus[pid] = Focus(id: id)
            presentations[pid]?.focused = id
        }
        guard first, let observer = observers[pid] else { return }
        let generation = desktopClickGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self, weak observer] in
            guard let self, self.desktopClickGeneration == generation, let observer, self.observers[pid] === observer,
                  let events = self.presentations.removeValue(forKey: pid) else { return }
            let windows = self.visibleWindows().filter { $0.pid == pid }
            let visible = Set(windows.map(\.id)).intersection(self.parked[pid] ?? [])
            let lostWindow = !(self.orderedIn[pid] ?? []).isSubset(of: visible)
            self.orderedIn[pid] = visible
            // A status item that toggles visibility may just have ordered the main window out.
            // Its sibling inheriting key status is not a request to open that sibling.
            guard !events.created.isEmpty || !lostWindow else { return }
            let id: CGWindowID?
            if let focused = events.focused, events.created.isEmpty || events.created.contains(focused) {
                id = focused
            } else if events.created.count == 1 {
                id = events.created.first
            } else {
                id = windows.first { events.created.contains($0.id) }?.id
            }
            if let id, events.previouslyParked.contains(id) { self.presentIfParked(pid: pid, id: id) }
        }
    }

    private func presentIfParked(pid: pid_t, id: CGWindowID) {
        guard parked[pid]?.contains(id) == true else { return }
        onWindowPresented?(pid, id)
    }

    // orderFrontRegardless() can change only the WindowServer stacking order. Match a real
    // front-window change to a click on that owner's status item before restoring anything.
    func mouseDown(at point: CGPoint, controlClick: Bool = false) {
        clickGeneration += 1
        click = nil
        guard !controlClick, !parked.isEmpty, let primary = NSScreen.screens.first else { return }
        let appKitY = primary.frame.maxY - point.y
        guard NSScreen.screens.contains(where: { screen in
            let frame = screen.frame
            let height = max(NSStatusBar.system.thickness, screen.safeAreaInsets.top)
            return point.x >= frame.minX && point.x < frame.maxX
                && appKitY <= frame.maxY && appKitY >= frame.maxY - height
        }) else { return }
        let windows = visibleWindows()
        click = MenuClick(point: point, front: windows.first?.id, parked: parked, onScreen: Set(windows.map(\.id)))
    }

    func mouseUp(at point: CGPoint) {
        guard let start = click else { return }
        click = nil
        guard hypot(start.point.x - point.x, start.point.y - point.y) <= 5 else { return }
        let generation = clickGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self, self.clickGeneration == generation else { return }
            let windows = self.visibleWindows()
            guard let front = windows.first, let previous = start.parked[front.pid],
                  front.id != start.front, previous.contains(front.id),
                  previous.intersection(start.onScreen).isSubset(of: Set(windows.map(\.id))),
                  self.parked[front.pid]?.contains(front.id) == true else { return }
            let pid = front.pid, id = front.id
            DispatchQueue.global(qos: .userInitiated).async {
                guard Self.ownsStatusItem(at: point, pid: pid) else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.clickGeneration == generation, self.visibleWindows().first?.id == id else { return }
                    self.presentIfParked(pid: pid, id: id)
                }
            }
        }
    }

    /// On systems that host status items in Control Center, the clicked CG window belongs to
    /// the host. The application's AXExtrasMenuBar still exposes its own items in Quartz coordinates.
    nonisolated static func ownsStatusItem(at point: CGPoint, pid: pid_t) -> Bool {
        let reader = AXWindowReader()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        guard let bar = reader.elementAttribute(kAXExtrasMenuBarAttribute as CFString, from: app, maxAttempts: 1) else { return false }
        AXUIElementSetMessagingTimeout(bar, 0.1)
        guard let items = reader.copyAttributeValue(kAXChildrenAttribute as CFString, from: bar, maxAttempts: 1)
                as? [AXUIElement] else { return false }
        return items.contains { reader.frame(of: $0, messagingTimeout: 0.1)?.contains(point) == true }
    }
}
