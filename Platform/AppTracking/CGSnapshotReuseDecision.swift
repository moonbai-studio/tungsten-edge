import CoreGraphics
import Foundation

/// Event-read CG full-table reuse gate (`DOCK_CG_SNAPSHOT_REUSE=0` disables all reuse;
/// `DOCK_TITLE_CG_REUSE=0` disables title-only reuse and restores legacy quiet-only behavior).
///
/// Design:
/// - Generations are split into **structural** (`cgStructuralGeneration`) and **title**
///   (`cgTitleGeneration`). Only `handleTitleChanged` advances title generation alone;
///   window move/resize/seat-bounds edits are tracked per-pid (`lastGeometryChangeByPID`) so an
///   unrelated app moving never invalidates the global cache.
/// - Both generations and the cache timestamp are sampled on MainActor **before** dispatching
///   the background capture. Cache age (`defaultMaxCacheAge = 2.0s`) is measured from the last
///   real capture (never extended by reuse hits) and is re-checked after the background AX read
///   before committing a reuse hit.
/// - Ordering invariant: the on-screen probe always runs **before** any fresh full capture;
///   the cached all-layer ID set is extracted directly from that fresh full capture's
///   `allLayerWindowIDs` (exact same WindowServer window universe as `CGWindowListCreate(.optionAll)`),
///   eliminating both a redundant IPC call and any inter-call race.
/// - Quiet reuse (`.quiet`) preserves the original boundary (on-screen probe + `belowNormalLayer`
///   veto). Title-only reuse (`.titleOnly`) adds the raw `.optionAll` ID probe, `absentProbe`,
///   `alpha <= 0` veto, AX bounds drift, per-pid geometry-change stamp, and off-screen tab-switch
///   guards.
enum CGSnapshotReuseDecision {
    /// Maximum cache age in seconds (monotonic clock), measured from the last real full capture
    /// and re-verified after the background AX read completes. Must stay below the 3s tombstone TTL.
    static let defaultMaxCacheAge: TimeInterval = 2.0

    enum ReuseMode: String, Equatable, Sendable {
        /// Neither structural nor title generation changed since the cached capture.
        case quiet
        /// Structural generation matches, title generation advanced, and `DOCK_TITLE_CG_REUSE` is on.
        case titleOnly
    }

    enum FreshReason: String, Equatable, Hashable, CaseIterable, Sendable {
        case disabled                     // DOCK_CG_SNAPSHOT_REUSE=0 (skips probes completely)
        case noCache
        case cachedCaptureFailed
        case cacheExpired
        case structuralEventSinceCache    // Non-title structural AX/workspace/screen/Space/lifecycle event
        case geometryChangedSinceCache    // This pid moved, resized, or had seat bounds updated since cache
        case titleEventSinceCacheDisabled // Title event since cache with DOCK_TITLE_CG_REUSE=0
        case missingAllWindowIDsCache     // Title event since cache but cached all-IDs set is nil
        case absenceClockRunning
        case phantomCandidate
        case absentProbeActive            // Title-only guard: seat has an active AbsentSeatProbeState
        case observerInactive             // No active AXObserver for this pid
        case probeFailed                  // On-screen or all-IDs probe returned nil
        case onScreenProbeChanged         // Layer-0 on-screen set changed (e.g. visible tab switch, minimize)
        case allWindowIDsProbeChanged     // Raw .optionAll ID set changed (e.g. background tab or transient window)
        case cachedLayerVeto              // AX listed an ID in cached belowNormalLayerWindowIDs
        case cachedAlphaVeto              // Title-only guard: AX listed an ID with cached alpha <= 0
        case axBoundsChanged              // Title-only guard: AX bounds diverged from seat's last AX bounds
        case offScreenTabSwitch           // Title-only guard: seat ID left AX while an unseated ID appeared
    }

    /// Static pre-check evaluated on MainActor when minting a ticket (before background probes).
    enum PreVerdict: Equatable, Sendable {
        case captureWithoutProbe
        case captureAndPrime(FreshReason)
        case probeThenCompare(ReuseMode)
    }

    struct Input: Equatable, Sendable {
        let reuseEnabled: Bool
        let titleReuseEnabled: Bool
        let hasCache: Bool
        let hasAllWindowIDsCache: Bool
        let cachedCaptureFailed: Bool
        let cacheAge: TimeInterval
        let structuralGenerationMatches: Bool
        let titleGenerationMatches: Bool
        let pidGeometryChangedSinceCache: Bool
        let hasAbsenceClock: Bool
        let hasPhantomCandidate: Bool
        let hasAbsentProbe: Bool
        let observerActive: Bool
    }

    static func preVerdict(_ input: Input) -> PreVerdict {
        guard input.reuseEnabled else { return .captureWithoutProbe }
        guard input.hasCache else { return .captureAndPrime(.noCache) }
        if input.cachedCaptureFailed { return .captureAndPrime(.cachedCaptureFailed) }
        if input.cacheAge >= defaultMaxCacheAge || input.cacheAge < 0 {
            return .captureAndPrime(.cacheExpired)
        }
        if !input.structuralGenerationMatches {
            return .captureAndPrime(.structuralEventSinceCache)
        }
        if input.hasAbsenceClock { return .captureAndPrime(.absenceClockRunning) }
        if input.hasPhantomCandidate { return .captureAndPrime(.phantomCandidate) }
        if !input.observerActive { return .captureAndPrime(.observerInactive) }
        if input.titleReuseEnabled && input.pidGeometryChangedSinceCache {
            return .captureAndPrime(.geometryChangedSinceCache)
        }
        if input.titleGenerationMatches {
            return .probeThenCompare(.quiet)
        }
        guard input.titleReuseEnabled else {
            return .captureAndPrime(.titleEventSinceCacheDisabled)
        }
        guard input.hasAllWindowIDsCache else {
            return .captureAndPrime(.missingAllWindowIDsCache)
        }
        if input.hasAbsentProbe { return .captureAndPrime(.absentProbeActive) }
        return .probeThenCompare(.titleOnly)
    }

    enum ProbeVerdict: Equatable, Sendable {
        case reuse
        case captureAndPrime(FreshReason)
    }

    /// Compares probes strictly against same-kind cached probes. Any `nil` probe immediately
    /// triggers a fresh capture so consecutive API failures never compare equal.
    static func probeVerdict(
        mode: ReuseMode,
        onScreenProbe: Set<CGWindowID>?,
        cachedOnScreenProbe: Set<CGWindowID>?,
        allWindowIDsProbe: Set<CGWindowID>? = nil,
        cachedAllWindowIDsProbe: Set<CGWindowID>? = nil
    ) -> ProbeVerdict {
        guard let onScreenProbe, let cachedOnScreenProbe else {
            return .captureAndPrime(.probeFailed)
        }
        guard onScreenProbe == cachedOnScreenProbe else {
            return .captureAndPrime(.onScreenProbeChanged)
        }
        switch mode {
        case .quiet:
            return .reuse
        case .titleOnly:
            guard let allWindowIDsProbe, let cachedAllWindowIDsProbe else {
                return .captureAndPrime(.probeFailed)
            }
            guard allWindowIDsProbe == cachedAllWindowIDsProbe else {
                return .captureAndPrime(.allWindowIDsProbeChanged)
            }
            return .reuse
        }
    }

    /// A cached table may never veto a window AX just listed: if the cache marks an AX window as
    /// below normal layer (`layer < 0`), force a fresh capture.
    static func cachedLayerVetoApplies(
        axWindowIDs: Set<CGWindowID>,
        cachedBelowNormalLayerIDs: Set<CGWindowID>
    ) -> Bool {
        !axWindowIDs.isDisjoint(with: cachedBelowNormalLayerIDs)
    }

    /// Title-only guard: if the cache holds `alpha <= 0` for any AX-listed window, force a fresh
    /// capture so a window fading in is never vetoed by a stale cache.
    static func cachedAlphaVetoApplies(
        axWindowIDs: Set<CGWindowID>,
        cachedAlphaByWindowID: [CGWindowID: Double]
    ) -> Bool {
        axWindowIDs.contains { id in
            guard let alpha = cachedAlphaByWindowID[id] else { return false }
            return alpha <= 0
        }
    }

    /// Title-only guard: detects window move/resize/cross-display drag even if the app suppressed
    /// move/resize notifications, comparing fresh AX bounds against the seat's stored AX bounds.
    static func axBoundsChanged(
        axBoundsByWindowID: [CGWindowID: CGRect],
        knownSeatBoundsByWindowID: [CGWindowID: CGRect]
    ) -> Bool {
        for (id, previousBounds) in knownSeatBoundsByWindowID {
            guard let currentBounds = axBoundsByWindowID[id] else { continue }
            if currentBounds != previousBounds {
                return true
            }
        }
        return false
    }

    /// Title-only second guard for off-screen / hidden tab switches where both `onScreen` and
    /// `.optionAll` ID sets stay unchanged: an existing seat ID disappeared from AX while an
    /// unseated ID appeared in the same read.
    static func offScreenTabSwitchSuspected(
        axWindowIDs: Set<CGWindowID>,
        seatCGIDs: Set<CGWindowID>
    ) -> Bool {
        guard !seatCGIDs.isEmpty, !axWindowIDs.isEmpty else { return false }
        return !seatCGIDs.isSubset(of: axWindowIDs) && !axWindowIDs.isSubset(of: seatCGIDs)
    }

    /// Structural-priority coalescing when a burst arrives while an event read is in flight.
    /// `existing` is the older source and `incoming` is the newer source: a structural `existing`
    /// cannot be downgraded to `.titleChanged` or `.frontmostPoll`, whereas two structural sources
    /// retain the newer `incoming`.
    static func coalescedTrailingSource(
        existing: InventoryReconcileSource?,
        incoming: InventoryReconcileSource
    ) -> InventoryReconcileSource {
        guard let existing else { return incoming }
        if isStructuralSource(existing) && !isStructuralSource(incoming) {
            return existing
        }
        return incoming
    }

    static func isStructuralSource(_ source: InventoryReconcileSource) -> Bool {
        switch source {
        case .titleChanged, .frontmostPoll:
            return false
        case .seed, .initialEnumeration, .windowCreated, .windowDestroyed,
             .focusChanged, .periodicReconcile, .absenceProbe:
            return true
        }
    }
}

/// Shadow-verification comparison between a reused CG snapshot and an immediately captured fresh
/// CG snapshot for the same pid and AX read. Covers seats, AX-listed windows, and all per-pid
/// CG windows (including background tabs). Used only when `DOCK_TITLE_CG_REUSE_SHADOW=1`.
enum CGSnapshotShadowDiff {
    static func mismatches(
        pid: pid_t,
        seatCGIDs: Set<CGWindowID>,
        axWindowIDs: Set<CGWindowID>,
        reused: AppTrackerCGWindowSnapshot,
        fresh: AppTrackerCGWindowSnapshot
    ) -> [String] {
        var diffs: [String] = []
        let reusedPidIDs = reused.windowIDsByPID[pid] ?? []
        let freshPidIDs = fresh.windowIDsByPID[pid] ?? []
        if reusedPidIDs != freshPidIDs {
            diffs.append("windowIDsByPID(\(pid)): reused=\(reusedPidIDs.sorted()) fresh=\(freshPidIDs.sorted())")
        }

        let relevant = seatCGIDs.union(axWindowIDs).union(reusedPidIDs).union(freshPidIDs)
        let reusedPresent = reused.allWindowIDs.intersection(relevant)
        let freshPresent = fresh.allWindowIDs.intersection(relevant)
        if reusedPresent != freshPresent {
            diffs.append("allWindowIDs: reused=\(reusedPresent.sorted()) fresh=\(freshPresent.sorted())")
        }

        let reusedOnScreen = reused.onScreenWindowIDs.intersection(relevant)
        let freshOnScreen = fresh.onScreenWindowIDs.intersection(relevant)
        if reusedOnScreen != freshOnScreen {
            diffs.append("onScreenWindowIDs: reused=\(reusedOnScreen.sorted()) fresh=\(freshOnScreen.sorted())")
        }

        for id in axWindowIDs.sorted() {
            let reusedAlphaZero = reused.alphaByWindowID[id].map { $0 <= 0 } ?? false
            let freshAlphaZero = fresh.alphaByWindowID[id].map { $0 <= 0 } ?? false
            if reusedAlphaZero != freshAlphaZero {
                diffs.append("alphaVeto(\(id)): reused=\(reusedAlphaZero) fresh=\(freshAlphaZero)")
            }
            let reusedBelow = reused.belowNormalLayerWindowIDs.contains(id)
            let freshBelow = fresh.belowNormalLayerWindowIDs.contains(id)
            if reusedBelow != freshBelow {
                diffs.append("belowLayerVeto(\(id)): reused=\(reusedBelow) fresh=\(freshBelow)")
            }
        }

        for id in relevant.sorted() {
            if reused.boundsByWindowID[id] != fresh.boundsByWindowID[id] {
                diffs.append("bounds(\(id)): reused=\(String(describing: reused.boundsByWindowID[id])) fresh=\(String(describing: fresh.boundsByWindowID[id]))")
            }
        }
        return diffs
    }
}

/// Hit-rate, probe-churn, race, and shadow-verification counters with explicit denominators.
struct CGSnapshotReuseMetrics: Equatable, Sendable {
    var totalEventReads: Int = 0
    /// End-to-end denominator for reads triggered by `.titleChanged` (includes expired/structural
    /// misses; never mixed with 2Hz `.frontmostPoll` reads).
    var titleTriggeredReads: Int = 0
    var titleTriggeredReused: Int = 0
    var quietProbeAttempts: Int = 0
    var titleProbeAttempts: Int = 0
    var reusedTotal: Int = 0
    var reusedQuiet: Int = 0
    var reusedTitle: Int = 0
    var freshTotal: Int = 0
    var freshByReason: [CGSnapshotReuseDecision.FreshReason: Int] = [:]

    var shadowCheckedTotal: Int = 0
    var shadowCheckedQuiet: Int = 0
    var shadowCheckedTitle: Int = 0
    var shadowRaceTotal: Int = 0
    var shadowRaceQuiet: Int = 0
    var shadowRaceTitle: Int = 0
    var shadowMismatchTotal: Int = 0
    var shadowMismatchQuiet: Int = 0
    var shadowMismatchTitle: Int = 0
    var shadowFreshCaptureFailed: Int = 0
    var shadowMismatchSamples: [String] = []

    var titleTriggeredHitRate: Double? {
        guard titleTriggeredReads > 0 else { return nil }
        return Double(titleTriggeredReused) / Double(titleTriggeredReads)
    }

    var titleProbeHitRate: Double? {
        guard titleProbeAttempts > 0 else { return nil }
        return Double(reusedTitle) / Double(titleProbeAttempts)
    }

    var onScreenProbeChangedCount: Int {
        freshByReason[.onScreenProbeChanged, default: 0]
    }

    var allIDsChurnMissCount: Int {
        freshByReason[.allWindowIDsProbeChanged, default: 0]
    }

    var offScreenTabSwitchMissCount: Int {
        freshByReason[.offScreenTabSwitch, default: 0]
    }

    mutating func recordReuse(
        mode: CGSnapshotReuseDecision.ReuseMode,
        source: InventoryReconcileSource
    ) {
        totalEventReads += 1
        reusedTotal += 1
        if source == .titleChanged {
            titleTriggeredReads += 1
            titleTriggeredReused += 1
        }
        switch mode {
        case .quiet:
            quietProbeAttempts += 1
            reusedQuiet += 1
        case .titleOnly:
            titleProbeAttempts += 1
            reusedTitle += 1
        }
    }

    mutating func recordFresh(
        reason: CGSnapshotReuseDecision.FreshReason,
        attemptedProbeMode: CGSnapshotReuseDecision.ReuseMode?,
        source: InventoryReconcileSource
    ) {
        totalEventReads += 1
        freshTotal += 1
        freshByReason[reason, default: 0] += 1
        if source == .titleChanged {
            titleTriggeredReads += 1
        }
        if let mode = attemptedProbeMode {
            switch mode {
            case .quiet: quietProbeAttempts += 1
            case .titleOnly: titleProbeAttempts += 1
            }
        }
    }

    mutating func recordShadowCheck(
        mode: CGSnapshotReuseDecision.ReuseMode,
        freshCaptureFailed: Bool,
        isRace: Bool,
        mismatches: [String]
    ) {
        if freshCaptureFailed {
            shadowFreshCaptureFailed += 1
            return
        }
        shadowCheckedTotal += 1
        switch mode {
        case .quiet: shadowCheckedQuiet += 1
        case .titleOnly: shadowCheckedTitle += 1
        }
        guard !mismatches.isEmpty else { return }
        if isRace {
            shadowRaceTotal += 1
            switch mode {
            case .quiet: shadowRaceQuiet += 1
            case .titleOnly: shadowRaceTitle += 1
            }
            return
        }
        shadowMismatchTotal += 1
        switch mode {
        case .quiet: shadowMismatchQuiet += 1
        case .titleOnly: shadowMismatchTitle += 1
        }
        if shadowMismatchSamples.count < 20 {
            shadowMismatchSamples.append("[\(mode.rawValue)] " + mismatches.joined(separator: "; "))
        }
    }

    var summaryLine: String {
        let triggeredRate = titleTriggeredHitRate.map { String(format: "%.1f%%", $0 * 100) } ?? "n/a"
        let probeRate = titleProbeHitRate.map { String(format: "%.1f%%", $0 * 100) } ?? "n/a"
        let reasons = freshByReason
            .sorted { $0.key.rawValue < $1.key.rawValue }
            .map { "\($0.key.rawValue)=\($0.value)" }
            .joined(separator: ",")
        return "total=\(totalEventReads) titleTriggered=\(titleTriggeredReused)/\(titleTriggeredReads) (\(triggeredRate)) reused=\(reusedTotal) (titleProbe=\(reusedTitle)/\(titleProbeAttempts) \(probeRate), quiet=\(reusedQuiet)/\(quietProbeAttempts)) fresh=\(freshTotal) onScreenChanged=\(onScreenProbeChangedCount) allIDsChurn=\(allIDsChurnMissCount) offScreenTab=\(offScreenTabSwitchMissCount) shadowChecked=\(shadowCheckedTotal) (title=\(shadowCheckedTitle), quiet=\(shadowCheckedQuiet)) shadowRace=\(shadowRaceTotal) shadowMismatch=\(shadowMismatchTotal) (title=\(shadowMismatchTitle), quiet=\(shadowMismatchQuiet), freshFailed=\(shadowFreshCaptureFailed)) reasons=[\(reasons)]"
    }
}
