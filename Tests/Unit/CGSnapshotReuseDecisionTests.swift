import CoreGraphics
import XCTest

/// Pure decision locks for CG full-table reuse: quiet vs title-only boundaries,
/// split structural/title generations, per-pid geometry invalidation, probe comparisons,
/// nil-failure fallback, alpha/layer/bounds/off-screen-tab guards, trailing-source coalescing,
/// shadow diffing, and hit-rate metrics.
final class CGSnapshotReuseDecisionTests: XCTestCase {
    private func input(
        reuseEnabled: Bool = true,
        titleReuseEnabled: Bool = true,
        hasCache: Bool = true,
        hasAllWindowIDsCache: Bool = true,
        cachedCaptureFailed: Bool = false,
        cacheAge: TimeInterval = 0.5,
        structuralGenerationMatches: Bool = true,
        titleGenerationMatches: Bool = true,
        pidGeometryChangedSinceCache: Bool = false,
        hasAbsenceClock: Bool = false,
        hasPhantomCandidate: Bool = false,
        hasAbsentProbe: Bool = false,
        observerActive: Bool = true
    ) -> CGSnapshotReuseDecision.Input {
        CGSnapshotReuseDecision.Input(
            reuseEnabled: reuseEnabled,
            titleReuseEnabled: titleReuseEnabled,
            hasCache: hasCache,
            hasAllWindowIDsCache: hasAllWindowIDsCache,
            cachedCaptureFailed: cachedCaptureFailed,
            cacheAge: cacheAge,
            structuralGenerationMatches: structuralGenerationMatches,
            titleGenerationMatches: titleGenerationMatches,
            pidGeometryChangedSinceCache: pidGeometryChangedSinceCache,
            hasAbsenceClock: hasAbsenceClock,
            hasPhantomCandidate: hasPhantomCandidate,
            hasAbsentProbe: hasAbsentProbe,
            observerActive: observerActive
        )
    }

    func testAllConditionsHeldProceedsToQuietProbe() {
        XCTAssertEqual(CGSnapshotReuseDecision.preVerdict(input()), .probeThenCompare(.quiet))
    }

    func testTitleGenerationMismatchProceedsToTitleOnlyProbeWhenEnabled() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.preVerdict(input(titleGenerationMatches: false)),
            .probeThenCompare(.titleOnly)
        )
    }

    func testTitleKillSwitchForcesCaptureOnTitleEventOnlyAndIgnoresPerPidGeometry() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.preVerdict(input(titleReuseEnabled: false, titleGenerationMatches: false)),
            .captureAndPrime(.titleEventSinceCacheDisabled)
        )
        XCTAssertEqual(
            CGSnapshotReuseDecision.preVerdict(
                input(titleReuseEnabled: false, titleGenerationMatches: true, pidGeometryChangedSinceCache: true)
            ),
            .probeThenCompare(.quiet)
        )
    }

    func testTitleEventWithoutAllIDsCacheForcesCapture() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.preVerdict(input(hasAllWindowIDsCache: false, titleGenerationMatches: false)),
            .captureAndPrime(.missingAllWindowIDsCache)
        )
    }

    func testKillSwitchSkipsProbeEntirely() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.preVerdict(input(reuseEnabled: false)),
            .captureWithoutProbe
        )
    }

    func testNoCacheCapturesAndPrimes() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.preVerdict(input(hasCache: false)),
            .captureAndPrime(.noCache)
        )
    }

    func testFailedCachedCaptureNeverReused() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.preVerdict(input(cachedCaptureFailed: true)),
            .captureAndPrime(.cachedCaptureFailed)
        )
    }

    func testExpiredCacheCaptures() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.preVerdict(
                input(cacheAge: CGSnapshotReuseDecision.defaultMaxCacheAge)
            ),
            .captureAndPrime(.cacheExpired)
        )
    }

    func testNegativeAgeIsExpiredNotEternal() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.preVerdict(input(cacheAge: -1)),
            .captureAndPrime(.cacheExpired)
        )
    }

    func testStructuralGenerationMismatchCapturesEvenWhenTitleReuseEnabled() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.preVerdict(
                input(structuralGenerationMatches: false, titleGenerationMatches: false)
            ),
            .captureAndPrime(.structuralEventSinceCache)
        )
    }

    func testPerPidGeometryChangeBlocksTitleOnlyWithoutBlockingQuiet() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.preVerdict(
                input(titleGenerationMatches: true, pidGeometryChangedSinceCache: true)
            ),
            .probeThenCompare(.quiet)
        )
        XCTAssertEqual(
            CGSnapshotReuseDecision.preVerdict(
                input(titleGenerationMatches: false, pidGeometryChangedSinceCache: true)
            ),
            .captureAndPrime(.geometryChangedSinceCache)
        )
    }

    func testAbsenceClockForcesCapture() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.preVerdict(input(hasAbsenceClock: true)),
            .captureAndPrime(.absenceClockRunning)
        )
    }

    func testPhantomCandidateForcesCapture() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.preVerdict(input(hasPhantomCandidate: true)),
            .captureAndPrime(.phantomCandidate)
        )
    }

    func testActiveAbsentProbeBlocksTitleOnlyReuseWithoutChangingQuietBoundary() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.preVerdict(input(titleGenerationMatches: true, hasAbsentProbe: true)),
            .probeThenCompare(.quiet)
        )
        XCTAssertEqual(
            CGSnapshotReuseDecision.preVerdict(input(titleGenerationMatches: false, hasAbsentProbe: true)),
            .captureAndPrime(.absentProbeActive)
        )
    }

    func testInactiveObserverForcesCapture() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.preVerdict(input(observerActive: false)),
            .captureAndPrime(.observerInactive)
        )
    }

    func testQuietProbeMatchReusesAndMismatchCaptures() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.probeVerdict(
                mode: .quiet,
                onScreenProbe: [1, 2, 3],
                cachedOnScreenProbe: [1, 2, 3]
            ),
            .reuse
        )
        XCTAssertEqual(
            CGSnapshotReuseDecision.probeVerdict(
                mode: .quiet,
                onScreenProbe: [1, 2],
                cachedOnScreenProbe: [1, 2, 3]
            ),
            .captureAndPrime(.onScreenProbeChanged)
        )
    }

    func testTitleOnlyProbeRequiresBothOnScreenAndAllWindowIDsMatch() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.probeVerdict(
                mode: .titleOnly,
                onScreenProbe: [10],
                cachedOnScreenProbe: [10],
                allWindowIDsProbe: [10, 11],
                cachedAllWindowIDsProbe: [10, 11]
            ),
            .reuse
        )
        XCTAssertEqual(
            CGSnapshotReuseDecision.probeVerdict(
                mode: .titleOnly,
                onScreenProbe: [11],
                cachedOnScreenProbe: [10],
                allWindowIDsProbe: [10, 11],
                cachedAllWindowIDsProbe: [10, 11]
            ),
            .captureAndPrime(.onScreenProbeChanged)
        )
        XCTAssertEqual(
            CGSnapshotReuseDecision.probeVerdict(
                mode: .titleOnly,
                onScreenProbe: [10],
                cachedOnScreenProbe: [10],
                allWindowIDsProbe: [10, 11, 12],
                cachedAllWindowIDsProbe: [10, 11]
            ),
            .captureAndPrime(.allWindowIDsProbeChanged)
        )
    }

    func testNilProbeAlwaysForcesFreshCaptureEvenConsecutively() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.probeVerdict(
                mode: .quiet,
                onScreenProbe: nil,
                cachedOnScreenProbe: nil
            ),
            .captureAndPrime(.probeFailed)
        )
        XCTAssertEqual(
            CGSnapshotReuseDecision.probeVerdict(
                mode: .titleOnly,
                onScreenProbe: [10],
                cachedOnScreenProbe: [10],
                allWindowIDsProbe: nil,
                cachedAllWindowIDsProbe: [10]
            ),
            .captureAndPrime(.probeFailed)
        )
        XCTAssertEqual(
            CGSnapshotReuseDecision.probeVerdict(
                mode: .titleOnly,
                onScreenProbe: [10],
                cachedOnScreenProbe: [10],
                allWindowIDsProbe: nil,
                cachedAllWindowIDsProbe: nil
            ),
            .captureAndPrime(.probeFailed)
        )
    }

    func testCachedLayerVetoAppliesOnlyWhenAXListsACachedBelowLayerID() {
        XCTAssertTrue(CGSnapshotReuseDecision.cachedLayerVetoApplies(
            axWindowIDs: [1, 2], cachedBelowNormalLayerIDs: [2, 9]
        ))
        XCTAssertFalse(CGSnapshotReuseDecision.cachedLayerVetoApplies(
            axWindowIDs: [1, 2], cachedBelowNormalLayerIDs: [9]
        ))
        XCTAssertFalse(CGSnapshotReuseDecision.cachedLayerVetoApplies(
            axWindowIDs: [1, 2], cachedBelowNormalLayerIDs: []
        ))
    }

    func testCachedAlphaVetoAppliesWhenAXListsZeroAlphaWindow() {
        XCTAssertTrue(CGSnapshotReuseDecision.cachedAlphaVetoApplies(
            axWindowIDs: [1, 2], cachedAlphaByWindowID: [1: 1.0, 2: 0.0]
        ))
        XCTAssertFalse(CGSnapshotReuseDecision.cachedAlphaVetoApplies(
            axWindowIDs: [1, 2], cachedAlphaByWindowID: [1: 1.0, 2: 0.5, 9: 0.0]
        ))
        XCTAssertFalse(CGSnapshotReuseDecision.cachedAlphaVetoApplies(
            axWindowIDs: [1, 2], cachedAlphaByWindowID: [:]
        ))
    }

    func testAXBoundsChangedDetectsMoveAndResizeWithoutFalsePositives() {
        let original = CGRect(x: 100, y: 100, width: 600, height: 400)
        let moved = CGRect(x: 1920, y: 100, width: 600, height: 400)
        let resized = CGRect(x: 100, y: 100, width: 700, height: 400)

        XCTAssertFalse(CGSnapshotReuseDecision.axBoundsChanged(
            axBoundsByWindowID: [10: original],
            knownSeatBoundsByWindowID: [10: original]
        ))
        XCTAssertTrue(CGSnapshotReuseDecision.axBoundsChanged(
            axBoundsByWindowID: [10: moved],
            knownSeatBoundsByWindowID: [10: original]
        ))
        XCTAssertTrue(CGSnapshotReuseDecision.axBoundsChanged(
            axBoundsByWindowID: [10: resized],
            knownSeatBoundsByWindowID: [10: original]
        ))
    }

    func testOffScreenTabSwitchSuspectedOnlyWhenSeatLeavesAndNewUnseatedIDAppears() {
        XCTAssertTrue(CGSnapshotReuseDecision.offScreenTabSwitchSuspected(
            axWindowIDs: [11], seatCGIDs: [10]
        ))
        XCTAssertFalse(CGSnapshotReuseDecision.offScreenTabSwitchSuspected(
            axWindowIDs: [10], seatCGIDs: [10]
        ))
        XCTAssertFalse(CGSnapshotReuseDecision.offScreenTabSwitchSuspected(
            axWindowIDs: [10, 11], seatCGIDs: [10]
        ))
        XCTAssertFalse(CGSnapshotReuseDecision.offScreenTabSwitchSuspected(
            axWindowIDs: [], seatCGIDs: [10]
        ))
    }

    func testCoalescedTrailingSourceGivesStructuralPriorityAndKeepsNewerStructural() {
        XCTAssertEqual(
            CGSnapshotReuseDecision.coalescedTrailingSource(existing: .focusChanged, incoming: .titleChanged),
            .focusChanged
        )
        XCTAssertEqual(
            CGSnapshotReuseDecision.coalescedTrailingSource(existing: .windowDestroyed, incoming: .titleChanged),
            .windowDestroyed
        )
        XCTAssertEqual(
            CGSnapshotReuseDecision.coalescedTrailingSource(existing: .windowCreated, incoming: .frontmostPoll),
            .windowCreated
        )
        XCTAssertEqual(
            CGSnapshotReuseDecision.coalescedTrailingSource(existing: .windowCreated, incoming: .windowDestroyed),
            .windowDestroyed
        )
        XCTAssertEqual(
            CGSnapshotReuseDecision.coalescedTrailingSource(existing: .titleChanged, incoming: .focusChanged),
            .focusChanged
        )
        XCTAssertEqual(
            CGSnapshotReuseDecision.coalescedTrailingSource(existing: .periodicReconcile, incoming: .titleChanged),
            .titleChanged
        )
        XCTAssertEqual(
            CGSnapshotReuseDecision.coalescedTrailingSource(existing: .periodicReconcile, incoming: .frontmostPoll),
            .frontmostPoll
        )
        XCTAssertEqual(
            CGSnapshotReuseDecision.coalescedTrailingSource(existing: .focusChanged, incoming: .periodicReconcile),
            .focusChanged
        )
        XCTAssertEqual(
            CGSnapshotReuseDecision.coalescedTrailingSource(existing: .periodicReconcile, incoming: .focusChanged),
            .focusChanged
        )
        XCTAssertEqual(
            CGSnapshotReuseDecision.coalescedTrailingSource(existing: nil, incoming: .titleChanged),
            .titleChanged
        )
    }

    func testShadowDiffCoversSeatsAXWindowsAndBackgroundTabs() {
        let rectA = CGRect(x: 0, y: 0, width: 500, height: 400)
        let rectB = CGRect(x: 1920, y: 0, width: 500, height: 400)
        let reused = AppTrackerCGWindowSnapshot(
            allWindowIDs: [10, 11],
            onScreenWindowIDs: [10],
            windowIDsByPID: [100: [10, 11]],
            alphaByWindowID: [10: 1.0, 11: 1.0],
            boundsByWindowID: [10: rectA, 11: rectA]
        )
        XCTAssertTrue(CGSnapshotShadowDiff.mismatches(
            pid: 100, seatCGIDs: [10], axWindowIDs: [10], reused: reused, fresh: reused
        ).isEmpty)

        // Background tab 11 (not in seats or AX) changed bounds -> must be caught by expanded scope.
        let bgDrifted = AppTrackerCGWindowSnapshot(
            allWindowIDs: [10, 11],
            onScreenWindowIDs: [10],
            windowIDsByPID: [100: [10, 11]],
            alphaByWindowID: [10: 1.0, 11: 1.0],
            boundsByWindowID: [10: rectA, 11: rectB]
        )
        let bgDiffs = CGSnapshotShadowDiff.mismatches(
            pid: 100, seatCGIDs: [10], axWindowIDs: [10], reused: reused, fresh: bgDrifted
        )
        XCTAssertEqual(bgDiffs.count, 1)
        XCTAssertTrue(bgDiffs[0].contains("bounds(11)"))
    }

    func testShadowDiffClassifySeparatesRaceNeedsReviewAndGenuineMismatch() {
        let relevantRace = CGSnapshotShadowDiff.classify(
            onScreenRelevantChanged: false,
            allIDsRelevantChanged: true,
            pidGeometryChanged: false,
            globalStructuralGenerationChanged: true,
            globalTitleGenerationChanged: false,
            recheckProbeFailed: false
        )
        XCTAssertEqual(relevantRace.verdict, .race)
        XCTAssertEqual(relevantRace.reasons, [.allIDsRelevantChanged, .globalStructuralGenChanged])

        let pidGeometryRace = CGSnapshotShadowDiff.classify(
            onScreenRelevantChanged: false,
            allIDsRelevantChanged: false,
            pidGeometryChanged: true,
            globalStructuralGenerationChanged: false,
            globalTitleGenerationChanged: false,
            recheckProbeFailed: false
        )
        XCTAssertEqual(pidGeometryRace.verdict, .race)
        XCTAssertEqual(pidGeometryRace.reasons, [.pidGeometryChanged])

        // Explained ONLY by global structural generation -> needs manual review, NOT race.
        let globalOnlyReview = CGSnapshotShadowDiff.classify(
            onScreenRelevantChanged: false,
            allIDsRelevantChanged: false,
            pidGeometryChanged: false,
            globalStructuralGenerationChanged: true,
            globalTitleGenerationChanged: false,
            recheckProbeFailed: false
        )
        XCTAssertEqual(globalOnlyReview.verdict, .needsReview)
        XCTAssertEqual(globalOnlyReview.reasons, [.globalStructuralGenChanged])

        // Unexplained divergence -> genuine mismatch.
        let genuineMismatch = CGSnapshotShadowDiff.classify(
            onScreenRelevantChanged: false,
            allIDsRelevantChanged: false,
            pidGeometryChanged: false,
            globalStructuralGenerationChanged: false,
            globalTitleGenerationChanged: false,
            recheckProbeFailed: false
        )
        XCTAssertEqual(genuineMismatch.verdict, .mismatch)
        XCTAssertTrue(genuineMismatch.reasons.isEmpty)
    }

    func testMetricsTracksTitleTriggeredFreshReasonsAndShadowClassificationSeparately() {
        var metrics = CGSnapshotReuseMetrics()
        metrics.recordFresh(reason: .noCache, attemptedProbeMode: nil, source: .frontmostPoll)
        metrics.recordFresh(reason: .onScreenProbeChanged, attemptedProbeMode: .quiet, source: .frontmostPoll)
        metrics.recordFresh(reason: .cacheExpiredAfterAX, attemptedProbeMode: nil, source: .titleChanged)
        metrics.recordReuse(mode: .titleOnly, source: .titleChanged)
        metrics.recordShadowCheck(
            mode: .titleOnly,
            freshCaptureFailed: false,
            classification: .init(verdict: .race, reasons: [.allIDsRelevantChanged]),
            mismatches: ["windowIDsByPID(100): diff"]
        )
        metrics.recordShadowCheck(
            mode: .titleOnly,
            freshCaptureFailed: false,
            classification: .init(verdict: .needsReview, reasons: [.globalStructuralGenChanged]),
            mismatches: ["bounds(10): diff"]
        )
        metrics.recordFresh(reason: .onScreenProbeChanged, attemptedProbeMode: .titleOnly, source: .titleChanged)
        metrics.recordFresh(reason: .allWindowIDsProbeChanged, attemptedProbeMode: .titleOnly, source: .titleChanged)
        metrics.recordFresh(reason: .absentProbeActive, attemptedProbeMode: nil, source: .titleChanged)

        XCTAssertEqual(metrics.titleTriggeredReads, 5)
        XCTAssertEqual(metrics.titleTriggeredReused, 1)
        XCTAssertEqual(metrics.titleTriggeredHitRate, 0.2)
        XCTAssertEqual(metrics.onScreenProbeChangedCount, 2)
        XCTAssertEqual(metrics.titleOnScreenProbeChangedCount, 1)
        XCTAssertNil(metrics.titleTriggeredFreshByReason[.noCache], "quiet poll misses must not pollute titleTriggeredFreshByReason")
        XCTAssertEqual(metrics.titleAllIDsChurnMissCount, 1)
        XCTAssertEqual(metrics.titleAbsentProbeActiveCount, 1)
        XCTAssertEqual(metrics.titleCacheExpiredAfterAXCount, 1)
        XCTAssertEqual(metrics.shadowRaceTitle, 1)
        XCTAssertEqual(metrics.shadowRaceByReason[.allIDsRelevantChanged], 1)
        XCTAssertEqual(metrics.shadowRaceSamples.count, 1)
        XCTAssertEqual(metrics.shadowNeedsReviewTitle, 1)
        XCTAssertEqual(metrics.shadowNeedsReviewByReason[.globalStructuralGenChanged], 1)
        XCTAssertEqual(metrics.shadowNeedsReviewSamples.count, 1)
        XCTAssertEqual(metrics.shadowMismatchTotal, 0)
        XCTAssertTrue(metrics.summaryLine.contains("titleTriggered=1/5"))
        XCTAssertTrue(metrics.summaryLine.contains("titleOnScreenChanged=1"))
        XCTAssertTrue(metrics.summaryLine.contains("titleExpiredAfterAX=1"))
        XCTAssertTrue(metrics.summaryLine.contains("shadowRace=1"))
        XCTAssertTrue(metrics.summaryLine.contains("shadowNeedsReview=1"))
    }
}
