import ApplicationServices
import Foundation
import os

struct AXElementKey: Hashable {
    let e: AXUIElement
    static func == (l: AXElementKey, r: AXElementKey) -> Bool { CFEqual(l.e, r.e) }
    func hash(into h: inout Hasher) { h.combine(CFHash(e)) }
}

enum WindowSubscriptionDiagnosticStatus: String {
    case none
    case present
    case destroyed = "dead(destroy)"
    case invalidAtRegistration = "dead(register)"
}

@MainActor
final class AppWindowObserver {
    typealias RegistrationOperation = (AXUIElement, WindowSubscriptionItem) -> AXError
    typealias GeometryRegistrationOperation = @Sendable (AXObserver?, pid_t, CFString, UnsafeMutableRawPointer?) -> AXError

    private final class GeometryCancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    private final class SendableAXObserverBox: @unchecked Sendable {
        let observer: AXObserver
        init(_ observer: AXObserver) { self.observer = observer }
    }

    let pid: pid_t
    private var observer: AXObserver?
    /// Dedicated `AXObserver` for background `AXWindowMoved` / `AXWindowResized` registration so
    /// off-main registration never mutates the main-thread `observer` concurrently.
    private var geometryObserver: AXObserver?
    private var geometryRegistrationToken: UInt64 = 0
    private var geometryCancelFlag: GeometryCancelFlag?
    private var registerNotification: RegistrationOperation?
    /// Per-window subscriptions, keyed by cgWindowID **and element** (`WindowSubscriptionLedger`).
    private var subscriptions = WindowSubscriptionLedger<AXElementKey>(instanceIDs: AppWindowObserver.instanceIDs)
    private static let instanceIDs = WindowSubscriptionInstanceIDs()
    private let clock: () -> TimeInterval
    private let observeGeometryNotifications: Bool
    /// Geometry notifications (`AXWindowMoved` / `AXWindowResized`) are only needed by title-only
    /// CG reuse and are registered off the main thread on a dedicated `AXObserver` with a 100ms
    /// timeout so a hung app cannot block the taskbar on `start()`.
    nonisolated private static let geometryRegistrationQueue = DispatchQueue(
        label: "com.caye.macosdockcc.v2.app-observer.geometry-registration",
        qos: .utility,
        attributes: .concurrent
    )
    private let geometryRegistrar: GeometryRegistrationOperation?

    /// Count of geometry notification registrations that failed even after retry (or failed to
    /// create the dedicated `AXObserver`).
    private(set) var geometryRegistrationFailureCount: Int = 0
    private(set) var geometryRegistrationCompleted: Bool = false
    private static let logger = Logger(subsystem: "com.caye.macosdockcc.v2", category: "app-window-observer")

    private func recordGeometryFailures(_ count: Int, stage: String) {
        guard count > 0 else { return }
        geometryRegistrationFailureCount += count
        Self.logger.notice("[cg-reuse] geometry pid=\(self.pid) stage=\(stage, privacy: .public) failed=\(count) total=\(self.geometryRegistrationFailureCount)")
    }

    /// AXObserverCreate 可能失败（观察器根本没建起来）。周期对账的跳读门控用它判断
    /// 该 pid 有没有事件覆盖——没有覆盖的 pid 永不跳读。
    var isActive: Bool { observer != nil }

    var onWindowCreated: ((pid_t) -> Void)?
    var onWindowDestroyed: ((pid_t, CGWindowID) -> Void)?
    var onWindowMinimized: ((pid_t, CGWindowID) -> Void)?
    var onWindowDeminiaturized: ((pid_t, CGWindowID) -> Void)?
    var onFocusedWindowChanged: ((pid_t) -> Void)?
    var onTitleChanged: ((pid_t, CGWindowID) -> Void)?
    var onWindowMoved: ((pid_t) -> Void)?
    var onWindowResized: ((pid_t) -> Void)?
    /// Diagnostics only: a destroy notification matched the current subscription instance, if any.
    var onSubscriptionDestroyNotified: ((pid_t, CGWindowID, UInt64?) -> Void)?

    enum Registration {
        case none
        case attempted(WindowSubscriptionAttemptReport)
        case retryDue(WindowSubscriptionRetryCandidate<AXElementKey>)
    }

    /// Wall-clock budget for one retry attempt, checked before every call after the first.
    static let retryTimeLimit: TimeInterval = 0.05

    private static let dropsDestroyNotifications = DebugSwitch.simulateNoDestroy.isEnabled()

    init(pid: pid_t, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         observeGeometryNotifications: Bool = true,
         registerNotification: RegistrationOperation? = nil,
         geometryRegistrar: GeometryRegistrationOperation? = nil) {
        self.pid = pid
        self.clock = clock
        self.observeGeometryNotifications = observeGeometryNotifications
        self.registerNotification = registerNotification
        self.geometryRegistrar = geometryRegistrar
    }

    deinit {
        MainActor.assumeIsolated { stop() }
    }

    func start() {
        guard observer == nil, AXIsProcessTrusted() else { return }

        var obs: AXObserver?
        let result = AXObserverCreate(pid, appWindowObserverCallback, &obs)
        guard result == .success, let obs else { return }

        let appElement = AXUIElementCreateApplication(pid)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        AXObserverAddNotification(obs, appElement, kAXWindowCreatedNotification as CFString, selfPtr)
        AXObserverAddNotification(obs, appElement, kAXFocusedWindowChangedNotification as CFString, selfPtr)

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
        registerNotification = { element, item in
            AXObserverAddNotification(obs, element, item.notificationName, selfPtr)
        }
        if observeGeometryNotifications {
            var geoObs: AXObserver?
            let geoResult = AXObserverCreate(pid, appWindowObserverCallback, &geoObs)
            if geoResult == .success, let geoObs {
                scheduleGeometryNotificationRegistration(geometryObserver: geoObs)
            } else {
                recordGeometryFailures(1, stage: "create")
            }
        }
    }

    nonisolated private static let geometryNotificationNames: [String] = [
        kAXWindowMovedNotification as String,
        kAXWindowResizedNotification as String,
    ]

    nonisolated private static func isGeometryRegistrationAcceptable(_ error: AXError) -> Bool {
        error == .success || error == .notificationAlreadyRegistered
    }

    private func scheduleGeometryNotificationRegistration(geometryObserver geoObs: AXObserver?) {
        geometryCancelFlag?.cancel()
        let cancelFlag = GeometryCancelFlag()
        geometryCancelFlag = cancelFlag
        geometryRegistrationToken &+= 1
        geometryRegistrationCompleted = false
        let token = geometryRegistrationToken
        let targetPID = pid
        let customRegistrar = geometryRegistrar
        let selfAddress = UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque())
        let observerBox = geoObs.map(SendableAXObserverBox.init)

        // Never bind `self` strongly on the background queue so `AppWindowObserver.deinit`
        // (`MainActor.assumeIsolated`) can never run off the main actor. The dedicated
        // `AXObserver`'s run-loop source is attached only back on MainActor if still live.
        let finish: @MainActor @Sendable (Int) -> Void = { [weak self] failures in
            self?.finishGeometryRegistration(
                token: token,
                observerBox: observerBox,
                succeededAny: failures < Self.geometryNotificationNames.count,
                failureCount: failures
            )
        }
        @Sendable func register(_ names: [String], retry: Bool, previousFailures: Int) {
            guard !cancelFlag.isCancelled else { return }
            let ptr = UnsafeMutableRawPointer(bitPattern: selfAddress)
            let bgAppElement: AXUIElement? = customRegistrar == nil ? {
                let el = AXUIElementCreateApplication(targetPID)
                _ = AXUIElementSetMessagingTimeout(el, 0.1)
                return el
            }() : nil

            var failures = previousFailures
            var pending: [String] = []
            for name in names {
                guard !cancelFlag.isCancelled else { return }
                let cfName = name as CFString
                let attempt: () -> AXError = {
                    if let customRegistrar {
                        return customRegistrar(observerBox?.observer, targetPID, cfName, ptr)
                    }
                    guard let obs = observerBox?.observer, let bgAppElement else { return .failure }
                    return AXObserverAddNotification(obs, bgAppElement, cfName, ptr)
                }
                let err = attempt()
                if Self.isGeometryRegistrationAcceptable(err) { continue }
                if retry || err == .notificationUnsupported {
                    failures += 1
                } else {
                    pending.append(name)
                }
            }
            guard !cancelFlag.isCancelled else { return }
            let finalFailures = failures
            if !pending.isEmpty {
                Self.geometryRegistrationQueue.asyncAfter(deadline: .now() + 1) { [pending] in
                    register(pending, retry: true, previousFailures: finalFailures)
                }
                return
            }
            DispatchQueue.main.async { finish(finalFailures) }
        }
        Self.geometryRegistrationQueue.async {
            register(Self.geometryNotificationNames, retry: false, previousFailures: 0)
        }
    }

    private func finishGeometryRegistration(
        token: UInt64,
        observerBox: SendableAXObserverBox?,
        succeededAny: Bool,
        failureCount: Int
    ) {
        guard geometryRegistrationToken == token,
              geometryCancelFlag?.isCancelled != true else { return }
        recordGeometryFailures(failureCount, stage: "register")
        geometryRegistrationCompleted = true
        if succeededAny, let geoObs = observerBox?.observer {
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(geoObs), .defaultMode)
            geometryObserver = geoObs
        }
    }

    /// Names registered for geometry notifications; empty when `observeGeometryNotifications` is false.
    var registeredGeometryNotificationNames: [CFString] {
        guard observeGeometryNotifications else { return [] }
        return Self.geometryNotificationNames.map { $0 as CFString }
    }

    #if DEBUG
    func dispatchNotificationForTesting(element: AXUIElement, notification: CFString) {
        handleNotification(element: element, notification: notification)
    }

    func startGeometryRegistrationForTesting() {
        guard observeGeometryNotifications else { return }
        scheduleGeometryNotificationRegistration(geometryObserver: nil)
    }

    func drainGeometryQueueForTesting() async {
        await withCheckedContinuation { continuation in
            Self.geometryRegistrationQueue.async(flags: .barrier) {
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }
    #endif

    func stop() {
        geometryCancelFlag?.cancel()
        geometryCancelFlag = nil
        geometryRegistrationToken &+= 1
        if let geoObs = geometryObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(geoObs), .defaultMode)
            geometryObserver = nil
        }
        if let obs = observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
            observer = nil
        }
        registerNotification = nil
        subscriptions.removeAll()
    }

    /// Subscribes `element` for `cgWindowID`, or renews the subscription when the window now answers
    /// with a different element. Called from **every** path that places a seat with an AX element in
    /// hand, including a seat that simply continues — that continuation call is what keeps the
    /// destroy subscription alive after an order-out/order-in blink.
    ///
    /// Initial and renewal attempts run now (same timing as the old new-seat registration); a due
    /// retry is only returned as a candidate, never run here (`performRetry`).
    func registerWindow(_ element: AXUIElement, cgWindowID: CGWindowID) -> Registration {
        guard let registerNotification else { return .none }
        let key = AXElementKey(e: element)
        let now = clock()
        guard let kind = subscriptions.attemptKind(cgWindowID: cgWindowID, element: key, now: now) else {
            return .none
        }
        if kind == .retry {
            let retryAt = subscriptions.record(for: cgWindowID)?.retryAt ?? now
            return .retryDue(WindowSubscriptionRetryCandidate(
                pid: pid, cgWindowID: cgWindowID, element: key, retryAt: retryAt
            ))
        }
        return .attempted(perform(registerNotification, key: key, cgWindowID: cgWindowID, kind: kind, timeLimit: nil))
    }

    func isRetryValid(_ candidate: WindowSubscriptionRetryCandidate<AXElementKey>) -> Bool {
        guard registerNotification != nil, candidate.pid == pid else { return false }
        return subscriptions.attemptKind(
            cgWindowID: candidate.cgWindowID, element: candidate.element, now: clock()
        ) == .retry
    }

    func performRetry(_ candidate: WindowSubscriptionRetryCandidate<AXElementKey>) -> WindowSubscriptionAttemptReport? {
        guard let registerNotification, isRetryValid(candidate) else { return nil }
        return perform(
            registerNotification, key: candidate.element, cgWindowID: candidate.cgWindowID, kind: .retry,
            timeLimit: Self.retryTimeLimit
        )
    }

    func isCovered(cgWindowID: CGWindowID) -> Bool {
        subscriptions.isCovered(cgWindowID: cgWindowID)
    }

    /// The element this window is subscribed with and its instance, for the absence probe
    /// (`AbsentSeatReleaseDecision`). Nil when the window was never registered.
    func subscribedElement(cgWindowID: CGWindowID) -> (element: AXUIElement, instanceID: UInt64)? {
        subscriptions.record(for: cgWindowID).map { ($0.element.e, $0.instanceID) }
    }

    func subscriptionStatus(cgWindowID: CGWindowID) -> WindowSubscriptionDiagnosticStatus {
        guard let record = subscriptions.record(for: cgWindowID) else { return .none }
        switch record.deathCause {
        case nil: return .present
        case .destroyNotified: return .destroyed
        case .registrationInvalid: return .invalidAtRegistration
        }
    }

    func receivedDestroy(cgWindowID: CGWindowID, instanceID: UInt64) -> Bool {
        guard let record = subscriptions.record(for: cgWindowID), record.instanceID == instanceID else { return false }
        return record.deathCause == .destroyNotified
    }

    func retainSubscriptions(keep: Set<CGWindowID>, activeSeats: Set<CGWindowID>)
        -> [(cgWindowID: CGWindowID, instanceID: UInt64, deathCause: WindowSubscriptionLedger<AXElementKey>.DeathCause?)] {
        subscriptions.retain(keep: keep, activeSeats: activeSeats)
    }

    private func perform(
        _ registerNotification: RegistrationOperation,
        key: AXElementKey,
        cgWindowID: CGWindowID,
        kind: WindowSubscriptionAttemptKind,
        timeLimit: TimeInterval?
    ) -> WindowSubscriptionAttemptReport {
        let start = clock()
        let begun = subscriptions.beginAttempt(cgWindowID: cgWindowID, element: key, kind: kind, now: start)
        var results: [WindowSubscriptionItem: AXError] = [:]
        var sawTimeout = false
        var sawFailure = false
        var stop: WindowSubscriptionStop = .completed
        attempt: for (index, item) in begun.items.enumerated() {
            switch WindowSubscriptionAttemptPolicy.step(
                item: item, index: index, sawTimeout: sawTimeout,
                elapsed: clock() - start, timeLimit: timeLimit
            ) {
            case .send: break
            case .skip: continue attempt
            case .stop(let reason):
                if let reason { stop = reason }
                break attempt
            }
            let result = registerNotification(key.e, item)
            results[item] = result
            subscriptions.record(cgWindowID: cgWindowID, item: item, result: result)
            if result == .invalidUIElement { stop = .dead; break attempt }
            if result == .cannotComplete { sawTimeout = true }
            switch result {
            case .success, .notificationAlreadyRegistered, .notificationUnsupported: break
            default: sawFailure = true
            }
        }
        if stop == .completed, sawTimeout { stop = .timeoutSkippedRest }
        let end = clock()
        subscriptions.finishAttempt(cgWindowID: cgWindowID, now: end, sawFailure: sawFailure)
        return WindowSubscriptionAttemptReport(
            pid: pid,
            cgWindowID: cgWindowID,
            kind: kind,
            instanceID: begun.instanceID,
            previousInstanceID: begun.previousInstanceID,
            results: results,
            stop: stop,
            covered: subscriptions.isCovered(cgWindowID: cgWindowID),
            durationMs: (end - start) * 1_000
        )
    }

    func handleDestroyed(element: AXUIElement) {
        // A destroyed element can no longer resolve its window id (`_AXUIElementGetWindow`
        // fails), so the subscription ledger is the lookup.
        if let hit = subscriptions.noteDestroyed(element: AXElementKey(e: element)) {
            onSubscriptionDestroyNotified?(pid, hit.cgWindowID, hit.removedInstanceID)
            onWindowDestroyed?(pid, hit.cgWindowID)
        }
    }

    fileprivate func handleNotification(element: AXUIElement, notification: CFString) {
        let notifStr = notification as String
        if notifStr == (kAXWindowCreatedNotification as String) {
            onWindowCreated?(pid)
        } else if notifStr == (kAXFocusedWindowChangedNotification as String) {
            onFocusedWindowChanged?(pid)
        } else if notifStr == (kAXUIElementDestroyedNotification as String) {
            if Self.dropsDestroyNotifications { return }
            handleDestroyed(element: element)
        } else if notifStr == (kAXWindowMiniaturizedNotification as String) {
            // Ledger fallback: a dropped minimize would leave `seat.isMinimized` false, and the
            // absence fallback relies on that flag for subscribed windows.
            if let cgID = AXWindowReader.cgWindowID(for: element)
                ?? subscriptions.cgWindowID(forElement: AXElementKey(e: element)) {
                onWindowMinimized?(pid, cgID)
            }
        } else if notifStr == (kAXWindowDeminiaturizedNotification as String) {
            if let cgID = AXWindowReader.cgWindowID(for: element)
                ?? subscriptions.cgWindowID(forElement: AXElementKey(e: element)) {
                onWindowDeminiaturized?(pid, cgID)
            }
        } else if notifStr == (kAXTitleChangedNotification as String) {
            if let cgID = AXWindowReader.cgWindowID(for: element)
                ?? subscriptions.cgWindowID(forElement: AXElementKey(e: element)) {
                onTitleChanged?(pid, cgID)
            }
        } else if notifStr == (kAXWindowMovedNotification as String) {
            onWindowMoved?(pid)
        } else if notifStr == (kAXWindowResizedNotification as String) {
            onWindowResized?(pid)
        }
    }
}

/// Outcome of one subscription attempt, for diagnostics.
struct WindowSubscriptionAttemptReport {
    let pid: pid_t
    let cgWindowID: CGWindowID
    let kind: WindowSubscriptionAttemptKind
    let instanceID: UInt64
    let previousInstanceID: UInt64?
    let results: [WindowSubscriptionItem: AXError]
    let stop: WindowSubscriptionStop
    let covered: Bool
    let durationMs: Double
}

private extension WindowSubscriptionItem {
    var notificationName: CFString {
        switch self {
        case .destroyed: return kAXUIElementDestroyedNotification as CFString
        case .miniaturized: return kAXWindowMiniaturizedNotification as CFString
        case .deminiaturized: return kAXWindowDeminiaturizedNotification as CFString
        case .titleChanged: return kAXTitleChangedNotification as CFString
        }
    }
}

private let appWindowObserverCallback: AXObserverCallback = { _, element, notification, refcon in
    guard let refcon else { return }
    let obs = Unmanaged<AppWindowObserver>.fromOpaque(refcon).takeUnretainedValue()
    let notif = notification
    let el = element
    DispatchQueue.main.async { [weak obs] in
        MainActor.assumeIsolated {
            obs?.handleNotification(element: el, notification: notif)
        }
    }
}
