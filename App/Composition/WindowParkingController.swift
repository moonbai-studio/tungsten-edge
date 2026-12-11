import AppKit
import ApplicationServices

enum WindowParkingOrigin { case individual, batch }

/// Front-to-back ordinary windows on the currently visible Spaces, including windows the
/// taskbar inventory has not discovered yet. Floating panels and the Finder desktop stay put.
struct VisibleApplicationWindow {
    let pid: pid_t
    let id: CGWindowID
    let bounds: CGRect

    static func current() -> [Self] {
        readCurrent() ?? []
    }

    static func readCurrent() -> [Self]? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        return windows.compactMap { info in
            guard info[kCGWindowLayer as String] as? Int == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let rect = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: rect), !frame.isEmpty else { return nil }
            return Self(pid: pid, id: id, bounds: frame)
        }
    }
}

/// The physical window remains open. All frames, including display bounds, are in AX/Quartz coordinates.
struct ParkedWindow: Codable, Equatable {
    let pid: pid_t
    let windowID: CGWindowID
    let groupID: String
    let processStartSeconds: Int64
    let processStartMicroseconds: Int32
    let originalFrame: CGRect
    let displayUUID: String
    let displayFrame: CGRect
    let visibleDisplayFrame: CGRect
    var cornerFrame: CGRect
    /// Absent in older journals and for windows hidden individually.
    var batchOrder: Int? = nil
    var origin: WindowParkingOrigin { batchOrder == nil ? .individual : .batch }

    static func key(for record: WindowRecord) -> String { "\(record.pid)/\(record.groupID)" }

    static func isAtEdge(_ frame: CGRect, in table: WindowDisplayAttribution.Table) -> Bool {
        guard !table.displays.isEmpty, !frame.isEmpty, !frame.isInfinite, !frame.isNull else { return false }
        return table.displays.allSatisfy { frame.intersection($0.cgFrame).width <= 1.5 }
    }

    static func corner(for frame: CGRect, source: WindowDisplayAttribution.Display,
                       table: WindowDisplayAttribution.Table) -> CGRect? {
        // Prefer the window's own display. A middle monitor can have a neighbour at both corners.
        for screen in [source] + table.displays.filter({ $0.uuid != source.uuid }) {
            let y = screen.visibleCGFrame.maxY - min(40, frame.height)
            for x in [screen.cgFrame.maxX - 1, screen.cgFrame.minX - frame.width + 1] {
                let candidate = CGRect(origin: CGPoint(x: x, y: y), size: frame.size)
                if isAtEdge(candidate, in: table) { return candidate }
            }
        }
        return nil
    }

    func restoreFrame(in table: WindowDisplayAttribution.Table) -> CGRect? {
        let home = table.displays.first { $0.uuid == displayUUID }
        if let home, home.cgFrame == displayFrame { return originalFrame }
        guard let destination = home ?? table.displays.first(where: { $0.uuid == table.primaryUUID })
                ?? table.displays.first else { return nil }
        let source = WindowDisplayAttribution.Display(uuid: displayUUID, cgFrame: displayFrame,
                                                     visibleCGFrame: visibleDisplayFrame)
        return WindowDisplayMove.targetFrame(window: originalFrame, from: source, to: destination)
    }

    /// AppKit can pull an ordered-in window just inside the corner before AX reports its creation.
    func isConstrainedCorner(_ frame: CGRect, in table: WindowDisplayAttribution.Table) -> Bool {
        guard frame.size == cornerFrame.size else { return false }
        return table.displays.contains { display in
            guard cornerFrame.intersects(display.cgFrame) else { return false }
            return [display.cgFrame, display.visibleCGFrame].contains { bounds in
                let x = max(bounds.minX, min(cornerFrame.minX, bounds.maxX - frame.width))
                let y = max(bounds.minY, min(cornerFrame.minY, bounds.maxY - frame.height))
                return abs(frame.minX - x) <= 2 && abs(frame.minY - y) <= 2
            }
        }
    }
}

/// The controller confines this object to its serial queue. Record the original frame on disk
/// before moving anything, so a crash between the AX write and its acknowledgement is recoverable.
final class WindowParkingSession: @unchecked Sendable {
    private(set) var entries: [String: ParkedWindow]
    // Only the last Show Desktop click is reversible with the button. Older entries still
    // have their original frames for taskbar clicks, setting changes, and crash recovery.
    private var lastDesktopBatch: Set<String>
    private var unavailableAtLastHide = Set<CGWindowID>()
    private let file: URL
    private let reader = AXWindowReader()
    private let resolve: (pid_t, CGWindowID) -> AXUIElement?
    private let visibleWindows: () -> [VisibleApplicationWindow]?
    private let focusedWindowID: (pid_t) -> CGWindowID?
    private let focus = AccessibilityWindowActionExecutor()

    init(file: URL, resolve: @escaping (pid_t, CGWindowID) -> AXUIElement? = { pid, wid in
        AXWindowReader().captureHandle(forPID: pid, cgWindowID: wid, messagingTimeout: 0.25)?.element
    }, visibleWindows: @escaping () -> [VisibleApplicationWindow]? = VisibleApplicationWindow.readCurrent,
         focusedWindowID: @escaping (pid_t) -> CGWindowID? = { pid in
             guard NSRunningApplication(processIdentifier: pid)?.isActive == true,
                   let window = AXWindowReader().focusedWindow(forPID: pid, messagingTimeout: 0.15) else { return nil }
             return AXWindowReader().cgWindowID(for: window, maxAttempts: 1)
         }) {
        self.file = file
        self.resolve = resolve
        self.visibleWindows = visibleWindows
        self.focusedWindowID = focusedWindowID
        entries = (try? Data(contentsOf: file)).flatMap {
            try? PropertyListDecoder().decode([String: ParkedWindow].self, from: $0)
        } ?? [:]
        lastDesktopBatch = Set(entries.filter { $0.value.origin == .batch }.keys)
    }

    @discardableResult
    private func save(_ entry: ParkedWindow?, for key: String) -> Bool {
        var next = entries
        next[key] = entry
        do {
            if next.isEmpty {
                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            } else {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try PropertyListEncoder().encode(next).write(to: file, options: .atomic)
            }
            entries = next
            if entry == nil { lastDesktopBatch.remove(key) }
            return true
        } catch {
            return false
        }
    }

    private struct ParkingMove {
        let element: AXUIElement
        let entry: ParkedWindow
    }

    private enum Candidate {
        case movable(ParkingMove), unavailable, ineligible
    }

    private func prepareMove(_ record: WindowRecord, table: WindowDisplayAttribution.Table,
                             batchOrder: Int? = nil) -> Candidate {
        if batchOrder != nil, NSRunningApplication(processIdentifier: record.pid)?.isHidden == true { return .ineligible }
        guard let wid = record.cgWindowID, let started = ProcessLiveness.startTime(pid: record.pid) else { return .ineligible }
        guard let element = resolve(record.pid, wid) else { return .unavailable }
        guard reader.boolAttribute("AXFullScreen" as CFString, from: element) != true,
              reader.boolAttribute(kAXMinimizedAttribute as CFString, from: element) != true else { return .ineligible }
        guard let original = reader.frame(of: element, messagingTimeout: 0.15) else { return .unavailable }
        guard let uuid = WindowDisplayAttribution.displayUUID(for: original, table: table),
              let display = table.displays.first(where: { $0.uuid == uuid }),
              !ParkedWindow.isAtEdge(original, in: table),
              let corner = ParkedWindow.corner(for: original, source: display, table: table) else { return .ineligible }
        if batchOrder != nil, reader.frameSettableStatus(of: element).position == .notSettable { return .ineligible }
        let entry = ParkedWindow(pid: record.pid, windowID: wid, groupID: record.groupID,
                                 processStartSeconds: Int64(started.tv_sec), processStartMicroseconds: started.tv_usec,
                                 originalFrame: original, displayUUID: uuid, displayFrame: display.cgFrame,
                                 visibleDisplayFrame: display.visibleCGFrame, cornerFrame: corner, batchOrder: batchOrder)
        return .movable(ParkingMove(element: element, entry: entry))
    }

    func park(_ record: WindowRecord, key: String, snapshot: DockSnapshot, table: WindowDisplayAttribution.Table) {
        guard entries[key] == nil, case let .movable(move) = prepareMove(record, table: table) else { return }
        park(move, record: record, key: key, snapshot: snapshot, table: table)
    }

    private func park(_ move: ParkingMove, record: WindowRecord, key: String, snapshot: DockSnapshot,
                      table: WindowDisplayAttribution.Table) {
        var entry = move.entry
        let element = move.element, original = entry.originalFrame, corner = entry.cornerFrame
        let handoff = entry.origin == .individual
            ? focus.findBackgroundActivationTarget(for: element, record: record, snapshot: snapshot) : .none
        guard save(entry, for: key) else { return }
        let result = reader.setFrame(corner, for: element, onlyIfCurrentMatches: original)
        if case let .failure(reason, _) = result, !reason.mayHaveMutatedWindow {
            save(nil, for: key)
            return
        }
        guard let actual = settledFrame(after: result, element: element, accepting: {
            ParkedWindow.isAtEdge($0, in: table)
        }) else { return }
        guard ParkedWindow.isAtEdge(actual, in: table) else {
            // A window can reject the write or clamp it to a different monitor. Undo a partial move.
            if actual != original {
                entry.cornerFrame = actual
                save(entry, for: key)
                let rollback = reader.setFrame(original, for: element, onlyIfCurrentMatches: actual)
                guard case .success = rollback else { return }
            }
            save(nil, for: key)
            return
        }
        if actual != corner {
            entry.cornerFrame = actual
            save(entry, for: key)
        }
        // Moving a window does not resign its keyboard focus. Give it to the window exposed by
        // the click, including a sibling of the same app. Never change focus after the user left.
        guard entry.origin == .individual, NSRunningApplication(processIdentifier: record.pid)?.isActive == true,
              let focused = reader.focusedWindow(forPID: record.pid), CFEqual(focused, element) else { return }
        let receiver: WindowRecord?
        switch handoff {
        case let .switchTo(_, _, id), let .siblingTakesOver(id): receiver = snapshot.windows[id]
        case .none: receiver = nil
        }
        if let next = receiver, let wid = next.cgWindowID {
            if focus.focusWindowEarly(pid: next.pid, cgWindowID: wid) { return }
            if let window = resolve(next.pid, wid),
               AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success,
               activate(NSRunningApplication(processIdentifier: next.pid)) { return }
        }
        // With no exposed window to receive typing, make the taskbar the active application.
        _ = activate(.current)
    }

    private func activate(_ app: NSRunningApplication?) -> Bool {
        if #available(macOS 14, *) { return app?.activate(options: []) == true }
        return app?.activate(options: [.activateIgnoringOtherApps]) == true
    }

    func toggleAllWindows(snapshot: DockSnapshot, table: WindowDisplayAttribution.Table) {
        guard !table.displays.isEmpty, let windows = visibleWindows() else { return }
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let records = Dictionary(snapshot.windows.values.compactMap { record in
            record.cgWindowID.map { ($0, record) }
        }, uniquingKeysWith: { first, _ in first })
        let parkedByID = Dictionary(entries.map { ($0.value.windowID, $0.key) }, uniquingKeysWith: { first, _ in first })
        var hiddenNow = Set<String>()
        var hasVisibleTarget = false
        var unavailable = Set<CGWindowID>()
        for (order, window) in windows.enumerated() {
            let atEdge = ParkedWindow.isAtEdge(window.bounds, in: table)
            let savedKey = parkedByID[window.id].flatMap { entries[$0]?.pid == window.pid ? $0 : nil }
            if savedKey != nil && atEdge { continue }
            let record: WindowRecord
            if let known = records[window.id], known.pid == window.pid {
                // A miniaturizing or ordered-out window can linger in CG for a frame.
                if lastDesktopBatch.isEmpty, savedKey == nil,
                   known.status != .active && known.status != .inactive { continue }
                record = known
            } else {
                guard let app = NSRunningApplication(processIdentifier: window.pid),
                      window.pid == getpid() || app.activationPolicy != .prohibited,
                      !app.isHidden else { continue }
                let id = WindowID(rawValue: "cgw-\(window.id)")
                record = WindowRecord(id: id, appID: AppID(rawValue: "pid-\(window.pid)"), pid: window.pid,
                                      bundleIdentifier: app.bundleIdentifier, title: "", bounds: window.bounds,
                                      status: .inactive, cgWindowID: window.id, isOnDesktop: true,
                                      groupID: savedKey.flatMap { entries[$0]?.groupID } ?? "")
            }
            switch prepareMove(record, table: table, batchOrder: order) {
            case .ineligible: continue
            case .unavailable:
                if !atEdge { unavailable.insert(window.id) }
            case let .movable(move):
                hasVisibleTarget = true
                let key = savedKey ?? ParkedWindow.key(for: record)
                park(move, record: record, key: key, snapshot: snapshot, table: table)
                if entries[key]?.origin == .batch { hiddenNow.insert(key) }
            }
        }
        // A new window can reach WindowServer before its app answers AX. An unchanged,
        // inaccessible window that was already there during the last hide shouldn't block undo.
        guard hasVisibleTarget || !unavailable.isSubset(of: unavailableAtLastHide) else {
            restoreWindows(origin: .batch, snapshot: snapshot, table: table, keys: lastDesktopBatch)
            return
        }
        if !hiddenNow.isEmpty {
            lastDesktopBatch = hiddenNow
            unavailableAtLastHide = unavailable
        }
        // Hand off keyboard focus just once, and only if it is still in a window we moved.
        if let pid = frontPID, pid != getpid(), let wid = focusedWindowID(pid),
           hiddenNow.contains(where: { entries[$0]?.pid == pid && entries[$0]?.windowID == wid }) {
            _ = activate(.current)
        }
    }

    func restoreWindows(origin: WindowParkingOrigin?, snapshot: DockSnapshot, table: WindowDisplayAttribution.Table,
                        keys: Set<String>? = nil) {
        // Restore the back windows first, preserving the overlap of the captured windows.
        let selected = entries.filter { (keys?.contains($0.key) ?? true) && (origin == nil || $0.value.origin == origin) }
        for (key, entry) in selected.sorted(by: { ($0.value.batchOrder ?? 0) > ($1.value.batchOrder ?? 0) }) {
            let current = snapshot.windows.values.first { $0.pid == entry.pid && $0.cgWindowID == entry.windowID }
                ?? snapshot.windows.values.first { $0.pid == entry.pid && $0.groupID == entry.groupID && $0.isOnDesktop }
            restore(key, current: current, table: table)
        }
    }

    /// A Dock click or Command-Tab can select a window without going through our taskbar.
    /// If the app has already opened or restored a visible window, leave its other windows parked.
    func restoreFocusedWindow(pid: pid_t, selectedWindow: CGWindowID?, snapshot: DockSnapshot,
                              table: WindowDisplayAttribution.Table) {
        guard let windows = visibleWindows()?.filter({ $0.pid == pid }) else { return }
        let visible = windows.filter { !ParkedWindow.isAtEdge($0.bounds, in: table) }
        let wid: CGWindowID
        if let focused = selectedWindow ?? focusedWindowID(pid) {
            wid = focused
        } else {
            // Some apps have not established an AX focus window when the Dock activates them.
            // Use their frontmost parked window on this Space. Clicking Finder's desktop has no window target.
            guard visible.isEmpty, let app = NSRunningApplication(processIdentifier: pid), app.isActive,
                  !FinderWindowRules.isFinder(bundleIdentifier: app.bundleIdentifier),
                  let front = windows.first(where: { window in
                      entries.values.contains { $0.pid == pid && $0.windowID == window.id }
                  }) else { return }
            wid = front.id
        }
        let current = snapshot.windows.values.first { $0.pid == pid && $0.cgWindowID == wid }
        guard let (key, _) = entries.first(where: { _, entry in
            entry.pid == pid && (entry.windowID == wid || entry.groupID == current?.groupID)
        }) else { return }
        guard selectedWindow != nil || visible.isEmpty || visible.contains(where: { $0.id == wid }) else { return }
        restore(key, current: current, table: table, afterPresentation: true)
    }

    /// An inactive app can make a window key without moving it above its siblings in WindowServer.
    /// Verify that the exact window it presented is present on the current Space.
    func restorePresentedWindow(key: String, pid: pid_t, id: CGWindowID, table: WindowDisplayAttribution.Table) {
        guard entries[key]?.windowID == id, visibleWindows()?.contains(where: { $0.pid == pid && $0.id == id }) == true else { return }
        restore(key, current: nil, table: table, afterPresentation: true)
    }

    @discardableResult
    func restore(_ key: String, current: WindowRecord?, table: WindowDisplayAttribution.Table,
                 forActivation: Bool = false, afterPresentation: Bool = false) -> Bool {
        guard let entry = entries[key] else { return true }
        guard let started = ProcessLiveness.startTime(pid: entry.pid) else {
            if !ProcessLiveness.isAlive(pid: entry.pid) { save(nil, for: key) }
            return false
        }
        guard started.tv_sec == entry.processStartSeconds, started.tv_usec == entry.processStartMicroseconds else {
            save(nil, for: key)
            return false
        }
        // A native tab switch changes the CG id of this same physical window.
        let wid = current.flatMap { $0.pid == entry.pid && $0.groupID == entry.groupID ? $0.cgWindowID : nil }
            ?? entry.windowID
        if forActivation, let app = NSRunningApplication(processIdentifier: entry.pid), app.isHidden {
            guard app.unhide() else { return false }
            let deadline = ProcessInfo.processInfo.systemUptime + 0.2
            while app.isHidden && ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.015)
            }
        }
        guard let element = resolve(entry.pid, wid) else {
            if let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, wid) as? [[String: Any]], list.isEmpty {
                save(nil, for: key)
            }
            return false
        }
        guard let frame = reader.frame(of: element, messagingTimeout: 0.15),
              let destination = entry.restoreFrame(in: table) else { return false }
        let nearSavedCorner = abs(frame.minX - entry.cornerFrame.minX) <= 2
            && abs(frame.minY - entry.cornerFrame.minY) <= 64
        if !nearSavedCorner && !ParkedWindow.isAtEdge(frame, in: table)
            && !(afterPresentation && entry.isConstrainedCorner(frame, in: table)) {
            // The user or the owning app already moved the window back.
            return save(nil, for: key)
        }
        let result = reader.setFrame(destination, for: element, onlyIfCurrentMatches: frame)
        guard let actual = settledFrame(after: result, element: element, accepting: {
            !ParkedWindow.isAtEdge($0, in: table)
        }), !ParkedWindow.isAtEdge(actual, in: table) else {
            return false
        }
        return save(nil, for: key)
    }

    // Some applications acknowledge AXPosition before their frame read catches up.
    // Poll only an uncertain write. A confirmed move has no extra wait.
    private func settledFrame(after result: AXWindowFrameWriteResult, element: AXUIElement,
                              accepting accepts: (CGRect) -> Bool) -> CGRect? {
        var frame: CGRect?
        switch result {
        case let .success(actual): return actual
        case let .failure(.verificationMismatch(_, actual), _): frame = actual
        case let .failure(reason, _):
            guard reason.mayHaveMutatedWindow else { return nil }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.2
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let frame, accepts(frame) { break }
            Thread.sleep(forTimeInterval: 0.015)
            frame = reader.frame(of: element, messagingTimeout: 0.05) ?? frame
        }
        return frame
    }
}

/// Serialise only corner moves and their dependent actions. Ordinary taskbar clicks continue
/// through the existing intent pipeline. The latest pending click controls what its card shows.
@MainActor
final class WindowParkingController {
    private let queue: DispatchQueue
    private let session: WindowParkingSession
    private var entries: [String: ParkedWindow]
    private struct Pending {
        let token = UUID()
        let hidden: Bool
    }
    private var pending: [String: Pending] = [:]
    private var changingGroup = false
    private var deferredActions: [@MainActor () -> Void] = []
    var didChange: (() -> Void)?
    var hasWork: Bool { changingGroup || !entries.isEmpty || !pending.isEmpty }
    var hasBatchWindows: Bool { entries.values.contains { $0.origin == .batch } }
    var parkedWindowIDs: [pid_t: Set<CGWindowID>] {
        var ids: [pid_t: Set<CGWindowID>] = [:]
        for (key, entry) in entries where pending[key] == nil {
            ids[entry.pid, default: []].insert(entry.windowID)
        }
        return ids
    }

    convenience init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let file = support.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.caye.macosdockcc.v2")
            .appendingPathComponent("ParkedWindows.plist")
        self.init(session: WindowParkingSession(file: file),
                  queue: DispatchQueue(label: "com.tungsten.edge.window-parking", qos: .userInitiated))
    }

    init(session: WindowParkingSession, queue: DispatchQueue) {
        self.session = session
        self.queue = queue
        entries = session.entries
    }

    private func key(for record: WindowRecord) -> String {
        let key = ParkedWindow.key(for: record)
        if pending[key] != nil || entries[key] != nil { return key }
        return entries.first { $0.value.pid == record.pid && $0.value.windowID == record.cgWindowID }?.key ?? key
    }

    func projected(_ raw: DockSnapshot) -> DockSnapshot {
        guard hasWork else { return raw }
        var result = raw
        for (id, var record) in raw.windows {
            let key = key(for: record)
            guard pending[key]?.hidden ?? (entries[key] != nil) else { continue }
            record.status = .hidden
            record.isOnDesktop = false
            if let entry = entries[key] {
                record.bounds = entry.originalFrame
                record.displayUUID = entry.displayUUID
            }
            result.windows[id] = record
        }
        return result
    }

    func handle(intent: UserIntent, request: PlatformActionRequest, snapshot: DockSnapshot,
                enabled: Bool, table: WindowDisplayAttribution.Table, onRestore: @escaping @MainActor () -> Void) -> Bool {
        guard intent.action == .toggle || intent.action == .activate else { return false }
        guard enabled || hasWork, let record = snapshot.windows[intent.windowID], record.cgWindowID != nil else { return false }
        let key = key(for: record)
        let hidden = pending[key]?.hidden ?? (entries[key] != nil)
        let park = intent.action == .toggle && enabled && !hidden
            && (request.kind == .minimizeWindow || pending[key]?.hidden == false)
        if park {
            submit(key: key, hidden: true) { session in
                session.park(record, key: key, snapshot: snapshot, table: table)
                return session.entries[key] != nil
            }
            return true
        }
        return restoreIfNeeded(record, table: table, forActivation: true, then: onRestore)
    }

    func restoreIfNeeded(_ record: WindowRecord, table: WindowDisplayAttribution.Table, forActivation: Bool = false,
                         then action: @escaping @MainActor () -> Void) -> Bool {
        if deferWhileChangingGroup(action) { return true }
        let key = key(for: record)
        guard entries[key] != nil || pending[key] != nil else { return false }
        submit(key: key, hidden: false, completion: action) { session in
            session.restore(key, current: record, table: table, forActivation: forActivation)
        }
        return true
    }

    private func submit(key: String, hidden: Bool, completion: (@MainActor () -> Void)? = nil,
                        work: @escaping @Sendable (WindowParkingSession) -> Bool) {
        let operation = Pending(hidden: hidden)
        pending[key] = operation
        didChange?()
        queue.async { [session] in
            let succeeded = work(session)
            let updated = session.entries
            DispatchQueue.main.async {
                self.entries = updated
                let latest = self.pending[key]?.token == operation.token
                if latest { self.pending[key] = nil }
                self.didChange?()
                if latest && succeeded { completion?() }
            }
        }
    }

    func toggleAllWindows(snapshot: DockSnapshot, table: WindowDisplayAttribution.Table) {
        changeGroup { $0.toggleAllWindows(snapshot: snapshot, table: table) }
    }

    func applicationActivated(pid: pid_t, selectedWindow: CGWindowID? = nil, snapshot: DockSnapshot,
                              table: WindowDisplayAttribution.Table) {
        if deferWhileChangingGroup({
            self.applicationActivated(pid: pid, selectedWindow: selectedWindow, snapshot: snapshot, table: table)
        }) { return }
        guard entries.values.contains(where: { $0.pid == pid }) else { return }
        changeGroup { $0.restoreFocusedWindow(pid: pid, selectedWindow: selectedWindow, snapshot: snapshot, table: table) }
    }

    func windowPresented(pid: pid_t, id: CGWindowID, table: WindowDisplayAttribution.Table) {
        guard let key = entries.first(where: { $0.value.pid == pid && $0.value.windowID == id })?.key,
              pending[key] == nil else { return }
        if deferWhileChangingGroup({ self.windowPresented(pid: pid, id: id, table: table) }) { return }
        changeGroup { $0.restorePresentedWindow(key: key, pid: pid, id: id, table: table) }
    }

    func restoreAll(snapshot: DockSnapshot, table: WindowDisplayAttribution.Table, origin: WindowParkingOrigin? = nil,
                    completion: (@MainActor () -> Void)? = nil) {
        guard hasWork else { completion?(); return }
        changeGroup(completion: completion) { $0.restoreWindows(origin: origin, snapshot: snapshot, table: table) }
    }

    /// The complete list of windows in the group is discovered off the main thread. A click
    /// during that read/move must plan against the finished group, in the order it was received.
    func deferWhileChangingGroup(_ action: @escaping @MainActor () -> Void) -> Bool {
        guard changingGroup else { return false }
        deferredActions.append(action)
        return true
    }

    private func changeGroup(completion: (@MainActor () -> Void)? = nil,
                             work: @escaping @Sendable (WindowParkingSession) -> Void) {
        if deferWhileChangingGroup({ self.changeGroup(completion: completion, work: work) }) { return }
        changingGroup = true
        queue.async { [session] in
            work(session)
            let updated = session.entries
            DispatchQueue.main.async {
                self.entries = updated
                self.changingGroup = false
                let waiting = self.deferredActions
                self.deferredActions.removeAll()
                self.didChange?()
                completion?()
                for action in waiting { action() }
            }
        }
    }
}
