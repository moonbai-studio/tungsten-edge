import AppKit
import ApplicationServices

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
}

/// The controller confines this object to its serial queue. Record the original frame on disk
/// before moving anything, so a crash between the AX write and its acknowledgement is recoverable.
final class WindowParkingSession: @unchecked Sendable {
    private(set) var entries: [String: ParkedWindow]
    private let file: URL
    private let reader = AXWindowReader()
    private let resolve: (pid_t, CGWindowID) -> AXUIElement?
    private let focus = AccessibilityWindowActionExecutor()

    init(file: URL, resolve: @escaping (pid_t, CGWindowID) -> AXUIElement? = { pid, wid in
        AXWindowReader().captureHandle(forPID: pid, cgWindowID: wid, messagingTimeout: 0.25)?.element
    }) {
        self.file = file
        self.resolve = resolve
        entries = (try? Data(contentsOf: file)).flatMap {
            try? PropertyListDecoder().decode([String: ParkedWindow].self, from: $0)
        } ?? [:]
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
            return true
        } catch {
            return false
        }
    }

    func park(_ record: WindowRecord, key: String, snapshot: DockSnapshot, table: WindowDisplayAttribution.Table) {
        guard entries[key] == nil, let wid = record.cgWindowID, let started = ProcessLiveness.startTime(pid: record.pid),
              let element = resolve(record.pid, wid),
              reader.boolAttribute("AXFullScreen" as CFString, from: element) != true,
              let original = reader.frame(of: element, messagingTimeout: 0.15),
              let uuid = WindowDisplayAttribution.displayUUID(for: original, table: table),
              let display = table.displays.first(where: { $0.uuid == uuid }),
              !ParkedWindow.isAtEdge(original, in: table),
              let corner = ParkedWindow.corner(for: original, source: display, table: table) else { return }

        let handoff = focus.findBackgroundActivationTarget(for: element, record: record, snapshot: snapshot)
        var entry = ParkedWindow(pid: record.pid, windowID: wid, groupID: record.groupID,
                                 processStartSeconds: Int64(started.tv_sec), processStartMicroseconds: started.tv_usec,
                                 originalFrame: original, displayUUID: uuid, displayFrame: display.cgFrame,
                                 visibleDisplayFrame: display.visibleCGFrame, cornerFrame: corner)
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
        guard NSRunningApplication(processIdentifier: record.pid)?.isActive == true,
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

    @discardableResult
    func restore(_ key: String, current: WindowRecord?, table: WindowDisplayAttribution.Table,
                 forActivation: Bool = false) -> Bool {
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
        if !nearSavedCorner && !ParkedWindow.isAtEdge(frame, in: table) {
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
    var didChange: (() -> Void)?
    var hasWork: Bool { !entries.isEmpty || !pending.isEmpty }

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

    func restoreAll(snapshot: DockSnapshot, table: WindowDisplayAttribution.Table,
                    completion: (@MainActor () -> Void)? = nil) {
        guard hasWork else { completion?(); return }
        queue.async { [session] in
            for (key, entry) in session.entries {
                let current = snapshot.windows.values.first { $0.pid == entry.pid && $0.groupID == entry.groupID }
                session.restore(key, current: current, table: table)
            }
            let updated = session.entries
            DispatchQueue.main.async {
                self.entries = updated
                self.didChange?()
                completion?()
            }
        }
    }
}
