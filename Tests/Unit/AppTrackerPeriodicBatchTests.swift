import ApplicationServices
import CoreGraphics
import XCTest

/// 周期对账批量后台读（schedulePeriodicBatchRead / completePeriodicBatch）的行为锁：
/// 每 pid 恰读一次并落地、在途事件读抑制批读、代际变更丢弃落地、`.unread` 不动座位状态。
@MainActor
final class AppTrackerPeriodicBatchTests: XCTestCase {
    private let pidA: pid_t = 4242
    private let pidB: pid_t = 4343
    private let cgWindowA: CGWindowID = 77
    private let cgWindowB: CGWindowID = 88

    func testBatchReadsEachTrackedPidOnceAndAppliesResult() async {
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Renamed A")]),
            pidB: .success([makeSnapshot(pid: pidB, cgWindowID: cgWindowB, title: "Renamed B")]),
        ])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            eventAXAsyncEnabled: true
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.installFixtureForTesting(makeApp(pid: pidB, cgWindowID: cgWindowB))

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: pidA))
        XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: pidB))

        await waitUntil {
            !tracker.hasPendingEventReadForTesting(pid: self.pidA)
                && !tracker.hasPendingEventReadForTesting(pid: self.pidB)
        }

        XCTAssertEqual(reader.readCount, 2)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.title, "Renamed A")
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidB)?.windowsByID[cgWindowB]?.title, "Renamed B")
    }

    func testInFlightEventReadSuppressesPeriodicBatchForThatPid() async {
        let reader = PeriodicBatchReader(
            resultsByPID: [pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")])],
            blocksTimedReads: true
        )
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { [snapshot = cgSnapshot()] in snapshot },
            eventAXAsyncEnabled: true
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))

        tracker.scheduleEventReadForTesting(pid: pidA, source: .windowCreated)
        XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: pidA))

        // 事件读在途 → 本轮批读必须跳过该 pid，不注册第二个 pending。
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())

        reader.releaseOne()
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        // 只有事件读那一次；批读没有为同 pid 排第二次。
        XCTAssertEqual(reader.readCount, 1)
    }

    func testGenerationBumpMidFlightDiscardsBatchLanding() async {
        let provider = BatchMutableProcessProvider()
        let reader = PeriodicBatchReader(
            resultsByPID: [pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Renamed A")])],
            blocksTimedReads: true
        )
        let tracker = AppTracker(
            reader: reader,
            processProvider: provider,
            eventAXAsyncEnabled: true
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        // 读还堵在探针里，此刻换代（pid 复用）：落地必须被身份检查拦下。
        provider.advanceGeneration()
        reader.releaseOne()
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.title, "Window")
    }

    func testUnreadBatchRoundLeavesSeatStateUntouched() async {
        let absence = Date(timeIntervalSince1970: 10)
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .unread(.cannotComplete)])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            eventAXAsyncEnabled: true
        )
        var app = makeApp(pid: pidA, cgWindowID: cgWindowA)
        app.windowsByID[cgWindowA]?.isMinimized = true
        app.windowsByID[cgWindowA]?.minAbsentSince = absence
        app.shadowTabCgIDs = [91, 92]
        tracker.installFixtureForTesting(app)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        let after = tracker.fixtureAppForTesting(pid: pidA)
        XCTAssertEqual(after?.windowOrder, [cgWindowA])
        XCTAssertEqual(after?.windowsByID[cgWindowA]?.title, "Window")
        XCTAssertEqual(after?.windowsByID[cgWindowA]?.minAbsentSince, absence)
        XCTAssertEqual(after?.shadowTabCgIDs, [91, 92])
        XCTAssertEqual(reader.readCount, 1)
    }

    // MARK: - 跳读门控集成（DOCK_RECONCILE_SKIP 默认开）

    func testQuiescentPidIsSkippedOnSecondBatch() async {
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")]),
        ])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            eventAXAsyncEnabled: true
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(reader.readCount, 1)

        // 第二轮：无事件、CG 集不变、上一轮无变化 → 跳过，连 pending 都不注册。
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        XCTAssertFalse(tracker.hasPendingEventReadForTesting(pid: pidA))
        await waitUntil(timeoutNanoseconds: 300_000_000) { reader.readCount > 1 }   // 短暂等待以证明确实没有读发生
        XCTAssertEqual(reader.readCount, 1)
    }

    func testMinimizeEventReopensGate() async {
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")]),
        ])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { [snapshot = cgSnapshot()] in snapshot },
            eventAXAsyncEnabled: true
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        XCTAssertEqual(reader.readCount, 1)

        // AX 最小化事件置脏 → 下一轮必须全读。
        tracker.minimizeForTesting(pid: pidA, cgWindowID: cgWindowA)
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(reader.readCount, 2)
    }

    func testCGSetChangeReopensGate() async {
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")]),
        ])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            eventAXAsyncEnabled: true
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        XCTAssertEqual(reader.readCount, 1)

        // 该 pid 的 CG layer-0 集合多了一个窗口 → 必须全读。
        let grown = AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB, 99],
            onScreenWindowIDs: [cgWindowA, cgWindowB, 99],
            windowIDsByPID: [pidA: [cgWindowA, 99], pidB: [cgWindowB]],
            alphaByWindowID: [:]
        )
        tracker.runPeriodicBatchForTesting(cgSnapshot: grown)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(reader.readCount, 2)
    }

    func testAbsenceClockKeepsReadingEveryBatch() async {
        // phantom 证据必须按原节奏采样：有缺席时钟的 pid 每一轮都读，绝不跳。
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .success([])])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            eventAXAsyncEnabled: true
        )
        var app = makeApp(pid: pidA, cgWindowID: cgWindowA)
        app.windowsByID[cgWindowA]?.isMinimized = true
        app.windowsByID[cgWindowA]?.isFocused = false
        app.windowsByID[cgWindowA]?.minAbsentSince = Date(timeIntervalSince1970: 10)
        app.windowsByID[cgWindowA]?.absenceEpisodeID = UUID()
        tracker.installFixtureForTesting(app)
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(reader.readCount, 1)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(reader.readCount, 2)
    }

    func testRefreshDueForcesReadAfterMaxSkipInterval() async {
        let uptime = UptimeBox(value: 1000)
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")]),
        ])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            eventAXAsyncEnabled: true,
            uptimeProvider: { uptime.value }
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        XCTAssertEqual(reader.readCount, 1)

        // 越过 30s 单调时钟兜底 → 强制全读。
        uptime.value = 1031
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(reader.readCount, 2)
    }

    func testUnreadRoundIsAlwaysRetried() async {
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .unread(.cannotComplete)])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            eventAXAsyncEnabled: true
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(reader.readCount, 2)
    }

    // MARK: - 前台缓存（下一轮 A）

    func testFrontmostCacheDrivesActiveHighlightWithoutWorkspaceQuery() {
        let tracker = AppTracker(
            reader: PeriodicBatchReader(resultsByPID: [:]),
            processProvider: BatchFixedProcessProvider(),
            eventAXAsyncEnabled: true
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))

        // 缓存说 pidA 在前台 → 该窗口是 active（真实 frontmostApplication 在测试进程里是别人）。
        tracker.setFrontmostPIDForTesting(pidA)
        tracker.rebuildSnapshotForTesting()
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-\(cgWindowA)")]?.status, .active)

        // 缓存改指别的进程 → 同一个座位立刻降级为 inactive。
        tracker.setFrontmostPIDForTesting(pidB)
        tracker.rebuildSnapshotForTesting()
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-\(cgWindowA)")]?.status, .inactive)
    }

    func testFrontmostCacheKillSwitchIgnoresCachedValue() {
        let tracker = AppTracker(
            reader: PeriodicBatchReader(resultsByPID: [:]),
            processProvider: BatchFixedProcessProvider(),
            eventAXAsyncEnabled: true,
            frontmostCacheEnabled: false
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))

        // DOCK_FRONTMOST_CACHE=0：每次真查 NSWorkspace，缓存值不参与判定；
        // 测试进程的真实前台不是 pidA，所以座位不会被点亮。
        tracker.setFrontmostPIDForTesting(pidA)
        tracker.rebuildSnapshotForTesting()
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-\(cgWindowA)")]?.status, .inactive)
    }

    // MARK: - CG 全表复用门控（DOCK_CG_SNAPSHOT_REUSE 默认开）

    private func makeCountingTracker(
        reuseEnabled: Bool = true,
        titleReuseEnabled: Bool = true,
        reconcileSkipEnabled: Bool = true,
        shadowEnabled: Bool = false,
        probeBox: ProbeBox,
        allIDsBox: OptionalProbeBox? = nil,
        counters: CGCallCounters,
        uptime: UptimeBox? = nil,
        reader: (any AppTrackerWindowReading)? = nil,
        snapshotBox: SnapshotBox? = nil,
        displayTable: WindowDisplayAttribution.Table = .empty
    ) -> AppTracker {
        let effectiveReader = reader ?? PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")]),
        ])
        let defaultSnapshot = cgSnapshot()
        let box = uptime
        let allBox = allIDsBox ?? OptionalProbeBox(value: [cgWindowA, cgWindowB])
        return AppTracker(
            reader: effectiveReader,
            processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: {
                counters.noteCapture()
                return snapshotBox?.value ?? defaultSnapshot
            },
            onScreenWindowIDsProvider: {
                counters.noteProbe()
                return probeBox.value
            },
            allWindowIDsProvider: {
                counters.noteAllIDsProbe()
                return allBox.value
            },
            eventAXAsyncEnabled: true,
            reconcileSkipEnabled: reconcileSkipEnabled,
            cgSnapshotReuseEnabled: reuseEnabled,
            titleCGReuseEnabled: titleReuseEnabled,
            titleCGReuseShadowEnabled: shadowEnabled,
            uptimeProvider: { box?.value ?? 1000 },
            displayTableProvider: { displayTable }
        )
    }

    private func runEventRead(_ tracker: AppTracker) async {
        tracker.scheduleEventReadForTesting(pid: pidA, source: .frontmostPoll)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
    }

    func testQuietSecondEventReadReusesCachedTable() async {
        let counters = CGCallCounters()
        let tracker = makeCountingTracker(probeBox: ProbeBox(value: [cgWindowA]), counters: counters)
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)          // 无缓存 → 探针 + 现拍，缓存接上
        XCTAssertNotNil(tracker.cgSnapshotCacheForTesting())
        let capturesAfterFirst = counters.captures

        await runEventRead(tracker)          // 安静 tick：探针相同 → 复用，全拍数不增
        XCTAssertEqual(counters.captures, capturesAfterFirst)
    }

    func testProbeChangeForcesFreshCapture() async {
        let counters = CGCallCounters()
        let probeBox = ProbeBox(value: [cgWindowA])
        let tracker = makeCountingTracker(probeBox: probeBox, counters: counters)
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)
        let capturesAfterFirst = counters.captures

        probeBox.value = [cgWindowA, cgWindowB]   // on-screen 集变了（如切了标签）
        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, capturesAfterFirst + 1)
    }

    func testEventGenerationBumpForcesFreshCapture() async {
        let counters = CGCallCounters()
        let tracker = makeCountingTracker(probeBox: ProbeBox(value: [cgWindowA]), counters: counters)
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)
        let capturesAfterFirst = counters.captures

        tracker.bumpCGEventGenerationForTesting()  // 期间来了 AX/workspace 事件
        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, capturesAfterFirst + 1)
    }

    func testCacheExpiryForcesFreshCapture() async {
        let counters = CGCallCounters()
        let uptime = UptimeBox(value: 1000)
        let tracker = makeCountingTracker(
            probeBox: ProbeBox(value: [cgWindowA]), counters: counters, uptime: uptime
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)
        let capturesAfterFirst = counters.captures

        uptime.value = 1000 + CGSnapshotReuseDecision.defaultMaxCacheAge + 0.1
        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, capturesAfterFirst + 1)
    }

    func testKillSwitchCapturesEveryTimeAndNeverProbes() async {
        let counters = CGCallCounters()
        let tracker = makeCountingTracker(
            reuseEnabled: false, probeBox: ProbeBox(value: [cgWindowA]), counters: counters
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)
        await runEventRead(tracker)
        // 与关门前逐位一致：每次事件读各现拍一张。探针计数只可能来自 rebuildSnapshot 的
        // on-screen 兜底（本用例 seats 不变、不重建），事件读路径必须一次探针都没拍。
        XCTAssertEqual(counters.captures, 2)
        XCTAssertEqual(counters.probes, 0)
        XCTAssertNil(tracker.cgSnapshotCacheForTesting())
    }

    /// A cached table may not veto: once AX lists an id the cache holds as below-normal-layer, the
    /// read captures fresh. Every other reuse condition holds here (observer active, fixed uptime,
    /// no event, unchanged probe), so only that check can cause the extra capture.
    func testCachedBelowLayerVetoForcesFreshCaptureAndSeatsRaisedWindow() async {
        let counters = CGCallCounters()
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([
                makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window"),
                makeSnapshot(pid: pidA, cgWindowID: cgWindowB, title: "Raised"),
            ]),
        ])
        let table = SnapshotBox(value: AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA], onScreenWindowIDs: [cgWindowA],
            windowIDsByPID: [pidA: [cgWindowA]], alphaByWindowID: [:],
            belowNormalLayerWindowIDs: [cgWindowB]
        ))
        let onScreen: Set<CGWindowID> = [cgWindowA]
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { counters.noteCapture(); return table.value },
            onScreenWindowIDsProvider: { counters.noteProbe(); return onScreen },
            eventAXAsyncEnabled: true,
            cgSnapshotReuseEnabled: true,
            uptimeProvider: { 1000 }
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)          // primes the cache; B is on the desktop layer → no seat
        XCTAssertNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowB])
        let tokenA = tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.token
        let capturesAfterFirst = counters.captures

        // B rises to layer 0 while off-screen: the layer-0 on-screen probe does not change.
        table.value = AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB], onScreenWindowIDs: [cgWindowA],
            windowIDsByPID: [pidA: [cgWindowA, cgWindowB]], alphaByWindowID: [:]
        )
        await runEventRead(tracker)

        XCTAssertEqual(counters.captures, capturesAfterFirst + 1)
        XCTAssertNotNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowB])
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.token, tokenA)
    }

    /// Accepted cost, pinned: a failed capture cannot veto, so a desktop-layer window is seated for
    /// that round and released by the next successful one.
    func testFailedCaptureSeatsDesktopLayerWindowUntilNextSuccessfulRound() async {
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([
                makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window"),
                makeSnapshot(pid: pidA, cgWindowID: cgWindowB, title: ""),
            ]),
        ])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            eventAXAsyncEnabled: true
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))

        tracker.runPeriodicBatchForTesting(cgSnapshot: .failed)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertNotNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowB])

        tracker.runPeriodicBatchForTesting(cgSnapshot: AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA], onScreenWindowIDs: [cgWindowA],
            windowIDsByPID: [pidA: [cgWindowA]], alphaByWindowID: [:],
            belowNormalLayerWindowIDs: [cgWindowB]
        ))
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowB])
        XCTAssertNotNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA])
    }

    // MARK: - Title-only CG snapshot reuse (`DOCK_TITLE_CG_REUSE`)

    /// Consecutive title changes with unchanged structure reuse the cached CG table within 2s
    /// and still land every single title update (never drops or merges titles).
    func testTitleChangesReuseCachedCGWithinTTLAndLandEveryTitle() async {
        let counters = CGCallCounters()
        let reader = MutableBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Initial")]),
        ])
        let uptime = UptimeBox(value: 1000.0)
        let tracker = makeCountingTracker(
            reconcileSkipEnabled: false,
            probeBox: ProbeBox(value: [cgWindowA]),
            allIDsBox: OptionalProbeBox(value: [cgWindowA, cgWindowB]),
            counters: counters,
            uptime: uptime,
            reader: reader
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker) // primes cache at t = 1000.0
        XCTAssertEqual(counters.captures, 1)
        XCTAssertEqual(counters.allIDsProbes, 0, "fresh capture primes all-layer IDs directly from full table")

        for (step, dt) in [(1, 0.4), (2, 0.9), (3, 1.5)] {
            uptime.value = 1000.0 + dt
            reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Title-\(step)")]), for: pidA)
            tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
            await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
            XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.title, "Title-\(step)")
        }

        XCTAssertEqual(counters.captures, 1, "all 3 title updates within 2s must reuse the single cached capture")
        let metrics = tracker.cgReuseMetricsForTesting()
        XCTAssertEqual(metrics.titleTriggeredReads, 3)
        XCTAssertEqual(metrics.titleTriggeredReused, 3)
        XCTAssertEqual(metrics.reusedTitle, 3)
        XCTAssertEqual(metrics.titleProbeAttempts, 3)
        XCTAssertEqual(tracker.cgSnapshotCacheForTesting()?.atUptime, 1000.0, "reuse hits must not extend cache TTL")
    }

    /// The 2s cache TTL is measured strictly from the last real full capture; consecutive
    /// title-reuse hits never extend it.
    func testTitleReuseNeverExtendsTwoSecondTTL() async {
        let counters = CGCallCounters()
        let reader = MutableBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "T0")]),
        ])
        let uptime = UptimeBox(value: 1000.0)
        let tracker = makeCountingTracker(
            reconcileSkipEnabled: false,
            probeBox: ProbeBox(value: [cgWindowA]),
            allIDsBox: OptionalProbeBox(value: [cgWindowA, cgWindowB]),
            counters: counters,
            uptime: uptime,
            reader: reader
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker) // real capture at 1000.0
        XCTAssertEqual(counters.captures, 1)

        for (i, t) in [1000.6, 1001.2, 1001.8].enumerated() {
            uptime.value = t
            reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "T\(i + 1)")]), for: pidA)
            tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
            await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
            XCTAssertEqual(counters.captures, 1)
            XCTAssertEqual(tracker.cgSnapshotCacheForTesting()?.atUptime, 1000.0)
        }

        // At 1002.05 (2.05s since real capture, even though last reuse was 0.25s ago): must recapture.
        uptime.value = 1002.05
        reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "T4")]), for: pidA)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertEqual(counters.captures, 2)
        XCTAssertEqual(tracker.cgSnapshotCacheForTesting()?.atUptime, 1002.05)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.title, "T4")
        let metrics = tracker.cgReuseMetricsForTesting()
        XCTAssertEqual(metrics.titleTriggeredReads, 4, "expired title read counts in titleTriggered denominator")
        XCTAssertEqual(metrics.titleTriggeredReused, 3)
    }

    /// If a slow background AX read pushes the cache past 2s before reuse is committed,
    /// the post-AX TTL recheck forces a fresh capture.
    func testPostAXTwoSecondExpiryForcesFreshCapture() async {
        let counters = CGCallCounters()
        let reader = MutableBatchReader(
            resultsByPID: [pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "T0")])],
            blocksTimedReads: false
        )
        let uptime = UptimeBox(value: 1000.0)
        let tracker = makeCountingTracker(
            reconcileSkipEnabled: false,
            probeBox: ProbeBox(value: [cgWindowA]),
            allIDsBox: OptionalProbeBox(value: [cgWindowA, cgWindowB]),
            counters: counters,
            uptime: uptime,
            reader: reader
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker) // primes at 1000.0
        XCTAssertEqual(counters.captures, 1)

        // Ticket minted at 1001.95 (under 2s), but AX takes until 1002.10 -> must expire and recapture.
        uptime.value = 1001.95
        reader.setBlocking(true)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { reader.readCount == 2 }
        uptime.value = 1002.10
        reader.setBlocking(false)
        reader.releaseOne()
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertEqual(counters.captures, 2)
        let metrics = tracker.cgReuseMetricsForTesting()
        XCTAssertEqual(metrics.freshByReason[.cacheExpiredAfterAX], 1)
        XCTAssertEqual(metrics.titleTriggeredFreshByReason[.cacheExpiredAfterAX], 1)
        XCTAssertEqual(metrics.titleCacheExpiredAfterAXCount, 1)
        XCTAssertEqual(metrics.titleProbeAttempts, 0, "post-AX expiry fires before probing and must not inflate titleProbeAttempts")
    }

    /// Native tab switch emitting only titleChanged: all-window-IDs stays identical ([10, 11]),
    /// only title and on-screen ID change (10 -> 11). The on-screen probe forces a fresh capture,
    /// seat token stays intact, activeCgID transitions 10 -> 11, and 10 enters formerCgIDs.
    func testTabSwitchDisguisedAsRenameForcesFreshCaptureAndPreservesSeat() async {
        let tabA: CGWindowID = 10
        let tabB: CGWindowID = 11
        let frame = CGRect(x: 100, y: 120, width: 700, height: 500)
        let counters = CGCallCounters()
        let reader = MutableBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: tabA, title: "Tab A", bounds: frame)]),
        ])
        let snapshotBox = SnapshotBox(value: AppTrackerCGWindowSnapshot(
            allWindowIDs: [tabA, tabB],
            onScreenWindowIDs: [tabA],
            windowIDsByPID: [pidA: [tabA, tabB]],
            alphaByWindowID: [tabA: 1.0, tabB: 1.0],
            boundsByWindowID: [tabA: frame, tabB: frame]
        ))
        let onScreenBox = ProbeBox(value: [tabA])
        let allIDsBox = OptionalProbeBox(value: [tabA, tabB])
        let tracker = makeCountingTracker(
            probeBox: onScreenBox,
            allIDsBox: allIDsBox,
            counters: counters,
            reader: reader,
            snapshotBox: snapshotBox
        )
        var app = makeApp(pid: pidA, cgWindowID: tabA)
        app.windowsByID[tabA]?.bounds = frame
        app.windowsByID[tabA]?.title = "Tab A"
        tracker.installFixtureForTesting(app)
        tracker.setObserverActiveForTesting(pid: pidA, active: true)
        let originalToken = tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[tabA]?.token

        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, 1)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.shadowTabCgIDs, [tabB])

        onScreenBox.value = [tabB]
        snapshotBox.value = AppTrackerCGWindowSnapshot(
            allWindowIDs: [tabA, tabB],
            onScreenWindowIDs: [tabB],
            windowIDsByPID: [pidA: [tabA, tabB]],
            alphaByWindowID: [tabA: 1.0, tabB: 1.0],
            boundsByWindowID: [tabA: frame, tabB: frame]
        )
        reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: tabB, title: "Tab B", bounds: frame)]), for: pidA)

        tracker.titleChangedForTesting(pid: pidA, cgWindowID: tabB)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertEqual(counters.captures, 2, "tab switch disguised as rename must trigger fresh CG capture")
        let after = tracker.fixtureAppForTesting(pid: pidA)
        XCTAssertEqual(after?.windowOrder, [tabB])
        XCTAssertEqual(after?.windowsByID[tabB]?.token, originalToken, "seat identity must survive tab switch")
        XCTAssertEqual(after?.windowsByID[tabB]?.title, "Tab B")
        XCTAssertTrue(after?.windowsByID[tabB]?.formerCgIDs.contains(tabA) == true)
        XCTAssertEqual(after?.shadowTabCgIDs, [tabA])
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().onScreenProbeChangedCount, 1)
    }

    /// Off-screen / hidden tab switch where both `onScreen` (`[]`) and `.optionAll` (`[10, 11]`)
    /// stay unchanged: seat 10 disappears from AX while unseated 11 appears -> off-screen tab
    /// guard forces a fresh capture.
    func testOffScreenHiddenTabSwitchForcesFreshCapture() async {
        let tabA: CGWindowID = 10
        let tabB: CGWindowID = 11
        let frame = CGRect(x: 100, y: 120, width: 700, height: 500)
        let counters = CGCallCounters()
        let reader = MutableBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: tabA, title: "Tab A", bounds: frame)]),
        ])
        let snapshotBox = SnapshotBox(value: AppTrackerCGWindowSnapshot(
            allWindowIDs: [tabA, tabB],
            onScreenWindowIDs: [],
            windowIDsByPID: [pidA: [tabA, tabB]],
            alphaByWindowID: [tabA: 1.0, tabB: 1.0],
            boundsByWindowID: [tabA: frame, tabB: frame]
        ))
        let tracker = makeCountingTracker(
            probeBox: ProbeBox(value: []),
            allIDsBox: OptionalProbeBox(value: [tabA, tabB]),
            counters: counters,
            reader: reader,
            snapshotBox: snapshotBox
        )
        var app = makeApp(pid: pidA, cgWindowID: tabA)
        app.isHidden = true
        app.windowsByID[tabA]?.bounds = frame
        app.windowsByID[tabA]?.title = "Tab A"
        tracker.installFixtureForTesting(app)
        tracker.setObserverActiveForTesting(pid: pidA, active: true)
        let originalToken = tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[tabA]?.token

        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, 1)

        // Hidden tab switch: onScreen stays [], allIDs stays [tabA, tabB], AX switches tabA -> tabB.
        reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: tabB, title: "Tab B", bounds: frame)]), for: pidA)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: tabB)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertEqual(counters.captures, 2, "hidden/off-screen tab switch must force fresh capture")
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().offScreenTabSwitchMissCount, 1)
        let after = tracker.fixtureAppForTesting(pid: pidA)
        XCTAssertEqual(after?.windowOrder, [tabB])
        XCTAssertEqual(after?.windowsByID[tabB]?.token, originalToken)
        XCTAssertEqual(after?.windowsByID[tabB]?.title, "Tab B")
    }

    /// Background tab created off-screen (only all-IDs grows) followed by immediate minimize:
    /// all-IDs probe catches the new tab during the title event so it enters shadowTabCgIDs,
    /// and the subsequent minimize folds both tabs into 1 seat.
    func testBackgroundTabCreationCaughtByAllIDsProbeAndFoldsOnMinimize() async {
        let tabA: CGWindowID = 10
        let bgTab: CGWindowID = 11
        let frame = CGRect(x: 100, y: 120, width: 700, height: 500)
        let counters = CGCallCounters()
        let reader = MutableBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: tabA, title: "Tab A", bounds: frame)]),
        ])
        let snapshotBox = SnapshotBox(value: AppTrackerCGWindowSnapshot(
            allWindowIDs: [tabA],
            onScreenWindowIDs: [tabA],
            windowIDsByPID: [pidA: [tabA]],
            alphaByWindowID: [tabA: 1.0],
            boundsByWindowID: [tabA: frame]
        ))
        let onScreenBox = ProbeBox(value: [tabA])
        let allIDsBox = OptionalProbeBox(value: [tabA])
        let tracker = makeCountingTracker(
            probeBox: onScreenBox,
            allIDsBox: allIDsBox,
            counters: counters,
            reader: reader,
            snapshotBox: snapshotBox
        )
        var app = makeApp(pid: pidA, cgWindowID: tabA)
        app.windowsByID[tabA]?.bounds = frame
        tracker.installFixtureForTesting(app)
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, 1)

        allIDsBox.value = [tabA, bgTab]
        snapshotBox.value = AppTrackerCGWindowSnapshot(
            allWindowIDs: [tabA, bgTab],
            onScreenWindowIDs: [tabA],
            windowIDsByPID: [pidA: [tabA, bgTab]],
            alphaByWindowID: [tabA: 1.0, bgTab: 1.0],
            boundsByWindowID: [tabA: frame, bgTab: frame]
        )
        reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: tabA, title: "Tab A (2)", bounds: frame)]), for: pidA)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: tabA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertEqual(counters.captures, 2, "background tab creation must invalidate via all-IDs probe")
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.shadowTabCgIDs, [bgTab])
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().allIDsChurnMissCount, 1)

        let staleFrame = CGRect(x: 10, y: 10, width: 400, height: 300)
        onScreenBox.value = []
        snapshotBox.value = AppTrackerCGWindowSnapshot(
            allWindowIDs: [tabA, bgTab],
            onScreenWindowIDs: [],
            windowIDsByPID: [pidA: [tabA, bgTab]],
            alphaByWindowID: [tabA: 1.0, bgTab: 1.0],
            boundsByWindowID: [tabA: frame, bgTab: staleFrame]
        )
        reader.setResult(.success([
            makeSnapshot(pid: pidA, cgWindowID: tabA, title: "Tab A (2)", bounds: frame, isMinimized: true),
            makeSnapshot(pid: pidA, cgWindowID: bgTab, title: "BG", bounds: staleFrame, isMinimized: true),
        ]), for: pidA)
        tracker.minimizeForTesting(pid: pidA, cgWindowID: tabA)
        await runEventRead(tracker)

        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowOrder, [tabA], "background tab must fold via shadow pool into single seat")
    }

    /// Closing a background tab shrinks the all-IDs probe while on-screen stays unchanged;
    /// the next title event captures fresh and removes the closed tab from shadowTabCgIDs.
    func testBackgroundTabCloseInvalidatesViaAllIDsProbe() async {
        let tabA: CGWindowID = 10
        let bgTab: CGWindowID = 11
        let counters = CGCallCounters()
        let reader = MutableBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: tabA, title: "Tab A")]),
        ])
        let snapshotBox = SnapshotBox(value: AppTrackerCGWindowSnapshot(
            allWindowIDs: [tabA, bgTab],
            onScreenWindowIDs: [tabA],
            windowIDsByPID: [pidA: [tabA, bgTab]],
            alphaByWindowID: [tabA: 1.0, bgTab: 1.0]
        ))
        let allIDsBox = OptionalProbeBox(value: [tabA, bgTab])
        let tracker = makeCountingTracker(
            probeBox: ProbeBox(value: [tabA]),
            allIDsBox: allIDsBox,
            counters: counters,
            reader: reader,
            snapshotBox: snapshotBox
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: tabA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.shadowTabCgIDs, [bgTab])

        allIDsBox.value = [tabA]
        snapshotBox.value = AppTrackerCGWindowSnapshot(
            allWindowIDs: [tabA],
            onScreenWindowIDs: [tabA],
            windowIDsByPID: [pidA: [tabA]],
            alphaByWindowID: [tabA: 1.0]
        )
        reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: tabA, title: "Tab A (1)")]), for: pidA)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: tabA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertEqual(counters.captures, 2)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.shadowTabCgIDs, [])
    }

    /// Focus followed by title during an in-flight read preserves `.focusChanged` as the coalesced
    /// trailing source and forces a fresh CG capture on the follow-up read.
    func testFocusThenTitleBurstDuringInFlightReadPreservesStructuralSourceAndCapturesFresh() async {
        let counters = CGCallCounters()
        let reader = MutableBatchReader(
            resultsByPID: [pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "T0")])],
            blocksTimedReads: false
        )
        let tracker = makeCountingTracker(
            probeBox: ProbeBox(value: [cgWindowA]),
            allIDsBox: OptionalProbeBox(value: [cgWindowA, cgWindowB]),
            counters: counters,
            reader: reader
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, 1)

        reader.setBlocking(true)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { reader.readCount == 2 }

        tracker.focusChangedForTesting(pid: pidA)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        XCTAssertEqual(
            tracker.trailingEventSourceForTesting(pid: pidA),
            .focusChanged,
            "trailing titleChanged must not downgrade queued structural focusChanged"
        )

        reader.setBlocking(false)
        reader.releaseOne()
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertEqual(counters.captures, 2, "structural focus event coalesced with title event must force fresh capture")
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().freshByReason[.structuralEventSinceCache], 1)
    }

    /// When invalidating an in-flight read with two structural sources, the newer trailing source
    /// wins (older in-flight is passed as `existing`, newer trailing as `incoming`). When the
    /// queued trailing source is `.titleChanged`, the structural in-flight source is preserved.
    func testInvalidateEventReadsRetainsNewerStructuralTrailingSource() async {
        let reader = MutableBatchReader(
            resultsByPID: [pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "T0")])],
            blocksTimedReads: true
        )
        let tracker = makeCountingTracker(
            probeBox: ProbeBox(value: [cgWindowA]),
            counters: CGCallCounters(),
            reader: reader
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))

        // Case 1: older in-flight `.windowCreated` + newer trailing `.windowDestroyed` -> keeps `.windowDestroyed`.
        tracker.scheduleEventReadForTesting(pid: pidA, source: .windowCreated)
        await waitUntil { reader.readCount == 1 }
        tracker.scheduleEventReadForTesting(pid: pidA, source: .windowDestroyed)
        tracker.invalidateEventReadsForTesting(pid: pidA)
        XCTAssertEqual(tracker.trailingEventSourceForTesting(pid: pidA), .windowDestroyed)

        reader.setBlocking(false)
        reader.releaseOne()
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        // Case 2: older in-flight `.windowCreated` + newer trailing `.titleChanged` -> keeps `.windowCreated`.
        reader.setBlocking(true)
        tracker.scheduleEventReadForTesting(pid: pidA, source: .windowCreated)
        await waitUntil { reader.readCount == 3 }
        tracker.scheduleEventReadForTesting(pid: pidA, source: .titleChanged)
        tracker.invalidateEventReadsForTesting(pid: pidA)
        XCTAssertEqual(tracker.trailingEventSourceForTesting(pid: pidA), .windowCreated)

        reader.setBlocking(false)
        reader.releaseOne()
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
    }

    /// Generations and timeline stamps are sampled before capture: a geometry or structural event
    /// arriving while a fresh capture is in flight invalidates the newly primed cache on the next read.
    func testMidCaptureGeometryEventInvalidatesNewlyPrimedCacheForThatPid() async {
        let counters = CGCallCounters()
        let reader = MutableBatchReader(
            resultsByPID: [pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "T0")])],
            blocksTimedReads: true
        )
        let tracker = makeCountingTracker(
            probeBox: ProbeBox(value: [cgWindowA]),
            allIDsBox: OptionalProbeBox(value: [cgWindowA, cgWindowB]),
            counters: counters,
            reader: reader
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        tracker.scheduleEventReadForTesting(pid: pidA, source: .frontmostPoll)
        await waitUntil { reader.readCount == 1 }

        // Mid-capture geometry event on pidA records a stamp AFTER the ticket's pre-capture stamp.
        tracker.windowMovedForTesting(pid: pidA)

        reader.setBlocking(false)
        reader.releaseOne()
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 1)

        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 2)
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().freshByReason[.geometryChangedSinceCache], 1)
    }

    /// Window move, resize, screen-parameter change, Space switch, and un-notified cross-display
    /// AX bounds drift all force fresh CG captures and keep display attribution immediate.
    func testMoveResizeScreenSpaceAndCrossDisplayAXBoundsDriftForceFreshCapture() async {
        let leftScreen = WindowDisplayAttribution.Display(
            uuid: "DISP-LEFT",
            cgFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080)
        )
        let rightScreen = WindowDisplayAttribution.Display(
            uuid: "DISP-RIGHT",
            cgFrame: CGRect(x: 1920, y: 0, width: 1920, height: 1080)
        )
        let displayTable = WindowDisplayAttribution.Table(displays: [leftScreen, rightScreen], primaryUUID: "DISP-LEFT")
        let leftFrame = CGRect(x: 100, y: 100, width: 600, height: 400)
        let rightFrame = CGRect(x: 2100, y: 100, width: 600, height: 400)

        let counters = CGCallCounters()
        let reader = MutableBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "W", bounds: leftFrame)]),
        ])
        let snapshotBox = SnapshotBox(value: AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA],
            onScreenWindowIDs: [cgWindowA],
            windowIDsByPID: [pidA: [cgWindowA]],
            alphaByWindowID: [cgWindowA: 1.0],
            boundsByWindowID: [cgWindowA: leftFrame]
        ))
        let tracker = makeCountingTracker(
            probeBox: ProbeBox(value: [cgWindowA]),
            allIDsBox: OptionalProbeBox(value: [cgWindowA]),
            counters: counters,
            reader: reader,
            snapshotBox: snapshotBox,
            displayTable: displayTable
        )
        var app = makeApp(pid: pidA, cgWindowID: cgWindowA)
        app.windowsByID[cgWindowA]?.bounds = leftFrame
        tracker.installFixtureForTesting(app)
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, 1)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.displayUUID, "DISP-LEFT")

        tracker.windowMovedForTesting(pid: pidA)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 2)

        tracker.windowResizedForTesting(pid: pidA)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 3)

        tracker.screenParametersChangedForTesting()
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 4)

        tracker.activeSpaceChangedForTesting()
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 5)

        // Even without a move notification, dragging to DISP-RIGHT changes AX bounds while probes
        // stay identical -> axBoundsChanged forces fresh capture and updates displayUUID at once.
        snapshotBox.value = AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA],
            onScreenWindowIDs: [cgWindowA],
            windowIDsByPID: [pidA: [cgWindowA]],
            alphaByWindowID: [cgWindowA: 1.0],
            boundsByWindowID: [cgWindowA: rightFrame]
        )
        reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "W-Right", bounds: rightFrame)]), for: pidA)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertEqual(counters.captures, 6, "AX bounds drift without move notification must still force fresh capture")
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.displayUUID, "DISP-RIGHT")
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().freshByReason[.axBoundsChanged], 1)
    }

    /// If a window moves silently and a 5s periodic batch read writes the new seat bounds (without
    /// refreshing the event-read CG cache), the subsequent title event still captures fresh instead
    /// of reusing stale CG bounds.
    func testPeriodicBatchSeatBoundsUpdateForcesFreshCaptureOnNextTitleEvent() async {
        let frameA = CGRect(x: 100, y: 100, width: 500, height: 400)
        let frameB = CGRect(x: 1200, y: 100, width: 500, height: 400)
        let counters = CGCallCounters()
        let reader = MutableBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "W", bounds: frameA)]),
        ])
        let snapshotBox = SnapshotBox(value: AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA],
            onScreenWindowIDs: [cgWindowA],
            windowIDsByPID: [pidA: [cgWindowA]],
            alphaByWindowID: [cgWindowA: 1.0],
            boundsByWindowID: [cgWindowA: frameA]
        ))
        let uptime = UptimeBox(value: 1000.0)
        let tracker = makeCountingTracker(
            reconcileSkipEnabled: false,
            probeBox: ProbeBox(value: [cgWindowA]),
            allIDsBox: OptionalProbeBox(value: [cgWindowA]),
            counters: counters,
            uptime: uptime,
            reader: reader,
            snapshotBox: snapshotBox
        )
        var app = makeApp(pid: pidA, cgWindowID: cgWindowA)
        app.windowsByID[cgWindowA]?.bounds = frameA
        tracker.installFixtureForTesting(app)
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker) // primes event-read CG cache with bounds = frameA at t=1000.0
        XCTAssertEqual(counters.captures, 1)

        // Window moves silently to frameB; 5s periodic batch runs at t=1000.5 with its own CG
        // snapshot and updates seat.bounds = frameB without touching event-read CG cache.
        uptime.value = 1000.5
        reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "W", bounds: frameB)]), for: pidA)
        let batchCG = AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA],
            onScreenWindowIDs: [cgWindowA],
            windowIDsByPID: [pidA: [cgWindowA]],
            alphaByWindowID: [cgWindowA: 1.0],
            boundsByWindowID: [cgWindowA: frameB]
        )
        // Force batch to read pidA (simulate 30s refresh or non-skip) by passing a grown or dirty state:
        tracker.runPeriodicBatchForTesting(cgSnapshot: batchCG)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.bounds, frameB)
        XCTAssertEqual(counters.captures, 1, "periodic batch does not invoke event-read cgSnapshotProvider")

        // Now a title event fires at t=1000.8; AX bounds == seat.bounds == frameB, so axBoundsChanged
        // alone would see no drift, but per-pid geometry stamp forces fresh capture.
        uptime.value = 1000.8
        snapshotBox.value = batchCG
        reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "W2", bounds: frameB)]), for: pidA)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertEqual(counters.captures, 2, "title event after 5s batch seat-bounds change must not reuse stale CG bounds")
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().freshByReason[.geometryChangedSinceCache], 1)
    }

    /// If a 5s periodic batch or a quiet reused read changes a pid's seat ID set (e.g. off-screen
    /// tab switch 10 -> 11 with identical bounds, or adding a new seat) without refreshing the
    /// event-read CG cache, the next title event must still capture fresh rather than reusing stale CG.
    func testOffScreenSeatIDChangeInBatchOrQuietReadForcesFreshCaptureOnNextTitleEvent() async {
        let tabA: CGWindowID = 10
        let tabB: CGWindowID = 11
        let newWin: CGWindowID = 12
        let frame = CGRect(x: 100, y: 120, width: 700, height: 500)
        let frameNew = CGRect(x: 200, y: 220, width: 500, height: 400)
        let counters = CGCallCounters()
        let reader = MutableBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: tabA, title: "Tab A", bounds: frame)]),
        ])
        let snapshotBox = SnapshotBox(value: AppTrackerCGWindowSnapshot(
            allWindowIDs: [tabA, tabB, newWin],
            onScreenWindowIDs: [],
            windowIDsByPID: [pidA: [tabA, tabB, newWin]],
            alphaByWindowID: [tabA: 1.0, tabB: 1.0, newWin: 1.0],
            boundsByWindowID: [tabA: frame, tabB: frame, newWin: frameNew]
        ))
        let uptime = UptimeBox(value: 1000.0)
        let tracker = makeCountingTracker(
            reconcileSkipEnabled: false,
            probeBox: ProbeBox(value: []),
            allIDsBox: OptionalProbeBox(value: [tabA, tabB, newWin]),
            counters: counters,
            uptime: uptime,
            reader: reader,
            snapshotBox: snapshotBox
        )
        var app = makeApp(pid: pidA, cgWindowID: tabA)
        app.isHidden = true
        app.windowsByID[tabA]?.bounds = frame
        tracker.installFixtureForTesting(app)
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        // Prime cache at t=1000.0 with seat [tabA].
        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, 1)

        // Part 1: 5s periodic batch switches seat 10 -> 11 (same bounds, off-screen).
        uptime.value = 1000.4
        reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: tabB, title: "Tab B", bounds: frame)]), for: pidA)
        tracker.runPeriodicBatchForTesting(cgSnapshot: snapshotBox.value)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowOrder, [tabB])
        XCTAssertEqual(counters.captures, 1)

        // Next title event sees seatCGIDs == [tabB] == axWindowIDs (offScreenTabSwitch would not
        // fire), yet per-pid stamp recorded on seat-ID change forces fresh capture.
        uptime.value = 1000.6
        reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: tabB, title: "Tab B2", bounds: frame)]), for: pidA)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: tabB)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 2, "title event after 5s batch seat-ID swap must capture fresh")
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().titleTriggeredFreshByReason[.geometryChangedSinceCache], 1)

        // Part 2: Quiet reused read adds a brand-new seat (newWin) without refreshing CG cache.
        uptime.value = 1000.8
        reader.setResult(.success([
            makeSnapshot(pid: pidA, cgWindowID: tabB, title: "Tab B2", bounds: frame),
            makeSnapshot(pid: pidA, cgWindowID: newWin, title: "New", bounds: frameNew),
        ]), for: pidA)
        await runEventRead(tracker) // quiet reuse (captures stays 2)
        XCTAssertEqual(counters.captures, 2)
        XCTAssertEqual(Set(tracker.fixtureAppForTesting(pid: pidA)?.windowOrder ?? []), [tabB, newWin])

        // Next title event sees [tabB, newWin] already seated -> per-pid stamp forces fresh capture.
        uptime.value = 1001.0
        reader.setResult(.success([
            makeSnapshot(pid: pidA, cgWindowID: tabB, title: "Tab B3", bounds: frame),
            makeSnapshot(pid: pidA, cgWindowID: newWin, title: "New", bounds: frameNew),
        ]), for: pidA)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: tabB)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 3, "title event after quiet read adding a new seat must capture fresh")
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().titleTriggeredFreshByReason[.geometryChangedSinceCache], 2)
    }

    /// Move/resize on either an unrelated app or this pid itself must never block `.quiet` reuse
    /// (including consecutive quiet polls); geometry stamps only gate `.titleOnly` reads, and
    /// quiet reuse keeps its original boundary (unaffected by `absentProbe`, `alpha == 0`, or AX bounds drift).
    func testUnrelatedAppAndOwnPidMovePreserveQuietReuseAcrossConsecutivePolls() async {
        let frameA = CGRect(x: 10, y: 20, width: 500, height: 400)
        let frameAMoved = CGRect(x: 90, y: 20, width: 500, height: 400)
        let hiddenID: CGWindowID = 99
        let counters = CGCallCounters()
        let reader = MutableBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "A", bounds: frameA)]),
            pidB: .success([makeSnapshot(pid: pidB, cgWindowID: cgWindowB, title: "B", bounds: frameA)]),
        ])
        let snapshotBox = SnapshotBox(value: AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB, hiddenID],
            onScreenWindowIDs: [cgWindowA, cgWindowB],
            windowIDsByPID: [pidA: [cgWindowA, hiddenID], pidB: [cgWindowB]],
            alphaByWindowID: [cgWindowA: 0.0, cgWindowB: 1.0, hiddenID: 1.0],
            boundsByWindowID: [cgWindowA: frameA, cgWindowB: frameA]
        ))
        let uptime = UptimeBox(value: 1000.0)
        let tracker = makeCountingTracker(
            probeBox: ProbeBox(value: [cgWindowA, cgWindowB]),
            allIDsBox: OptionalProbeBox(value: [cgWindowA, cgWindowB, hiddenID]),
            counters: counters,
            uptime: uptime,
            reader: reader,
            snapshotBox: snapshotBox
        )
        var appA = makeApp(pid: pidA, cgWindowID: cgWindowA)
        appA.windowsByID[hiddenID] = WindowEntry(
            cgWindowID: hiddenID,
            token: "tabgrp-\(pidA)-s2",
            title: "Hidden",
            bounds: frameA,
            isMinimized: false,
            isFocused: false,
            everSeenVisible: true,
            absentProbe: AbsentSeatProbeState(nextProbeUptime: 2000)
        )
        appA.windowOrder.append(hiddenID)
        tracker.installFixtureForTesting(appA)
        tracker.installFixtureForTesting(makeApp(pid: pidB, cgWindowID: cgWindowB))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)
        tracker.setObserverActiveForTesting(pid: pidB, active: true)
        tracker.setSubscribedElementForTesting(
            pid: pidA,
            cgWindowID: hiddenID,
            element: AXUIElementCreateApplication(pidA),
            instanceID: 42
        )

        await runEventRead(tracker) // primes cache at t=1000.0
        XCTAssertEqual(counters.captures, 1)

        // Unrelated pidB moves & resizes repeatedly while pidA has absentProbe + alpha==0 + AX bounds drift.
        uptime.value = 1000.3
        tracker.windowMovedForTesting(pid: pidB)
        tracker.windowResizedForTesting(pid: pidB)
        reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "A", bounds: frameAMoved)]), for: pidA)

        // Quiet poll on pidA MUST still reuse (unrelated pidB moves and title-only guards do not block quiet).
        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, 1, "unrelated app moving and title-only guards must not block quiet reuse")
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().reusedQuiet, 1)

        // pidA itself moves & resizes -> quiet polls (first and second) MUST still reuse!
        uptime.value = 1000.6
        tracker.windowMovedForTesting(pid: pidA)
        tracker.windowResizedForTesting(pid: pidA)
        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, 1, "pidA moving must not block first quiet reuse poll")
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().reusedQuiet, 2)

        uptime.value = 1000.9
        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, 1, "pidA moving must not block second consecutive quiet reuse poll")
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().reusedQuiet, 3)

        // Once a title event arrives on pidA, the per-pid geometry stamp DOES gate `.titleOnly`.
        uptime.value = 1001.1
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 2, "title event after pidA move must still capture fresh")
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().titleTriggeredFreshByReason[.geometryChangedSinceCache], 1)
    }

    /// Real `AppWindowObserver` move/resize notification dispatch and real
    /// `NSWorkspace.activeSpaceDidChangeNotification` posting invalidate the CG cache cleanly.
    func testGeometryAndSpaceNotificationWiringInvalidatesCache() async {
        let counters = CGCallCounters()
        let tracker = makeCountingTracker(
            probeBox: ProbeBox(value: [cgWindowA]),
            allIDsBox: OptionalProbeBox(value: [cgWindowA, cgWindowB]),
            counters: counters
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)
        let observer = tracker.installWindowObserverForTesting(pid: pidA) { _, _ in .success }
        XCTAssertEqual(
            observer.registeredGeometryNotificationNames.map { $0 as String },
            [kAXWindowMovedNotification as String, kAXWindowResizedNotification as String]
        )
        tracker.subscribeWorkspaceNotificationsForTesting()
        defer { tracker.stop() }

        await runEventRead(tracker) // primes cache (captures = 1)
        XCTAssertEqual(counters.captures, 1)

        // Dispatch real AXWindowMoved & AXWindowResized through observer
        let element = AXUIElementCreateApplication(pidA)
        observer.dispatchNotificationForTesting(element: element, notification: kAXWindowMovedNotification as CFString)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 2)

        observer.dispatchNotificationForTesting(element: element, notification: kAXWindowResizedNotification as CFString)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 3)

        // Post real NSWorkspace.activeSpaceDidChangeNotification
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: NSWorkspace.shared
        )
        try? await Task.sleep(nanoseconds: 20_000_000)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 4)
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().freshByReason[.structuralEventSinceCache], 1)
    }

    /// Cached alpha == 0 veto: when AX lists a window that had alpha == 0 in cache, title event
    /// must capture fresh so a fading-in window is never vetoed by stale cache.
    func testCachedAlphaZeroVetoForcesFreshCaptureAndSeatsWindow() async {
        let counters = CGCallCounters()
        let reader = MutableBatchReader(resultsByPID: [
            pidA: .success([
                makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Main"),
                makeSnapshot(pid: pidA, cgWindowID: cgWindowB, title: "FadingIn"),
            ]),
        ])
        let snapshotBox = SnapshotBox(value: AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB],
            onScreenWindowIDs: [cgWindowA],
            windowIDsByPID: [pidA: [cgWindowA, cgWindowB]],
            alphaByWindowID: [cgWindowA: 1.0, cgWindowB: 0.0]
        ))
        let tracker = makeCountingTracker(
            probeBox: ProbeBox(value: [cgWindowA]),
            allIDsBox: OptionalProbeBox(value: [cgWindowA, cgWindowB]),
            counters: counters,
            reader: reader,
            snapshotBox: snapshotBox
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)
        XCTAssertNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowB])
        XCTAssertEqual(counters.captures, 1)

        snapshotBox.value = AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB],
            onScreenWindowIDs: [cgWindowA],
            windowIDsByPID: [pidA: [cgWindowA, cgWindowB]],
            alphaByWindowID: [cgWindowA: 1.0, cgWindowB: 1.0]
        )
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertEqual(counters.captures, 2, "cached alpha == 0 veto must force fresh capture")
        XCTAssertNotNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowB])
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().freshByReason[.cachedAlphaVeto], 1)
    }

    /// Probe failure (`nil` from CGWindowListCreate or CGWindowListCopyWindowInfo) immediately
    /// falls back to fresh capture, including consecutive failures.
    func testProbeNullFailureFallsBackImmediatelyIncludingConsecutiveFailures() async {
        let counters = CGCallCounters()
        let onScreenBox = OptionalProbeBox(value: [cgWindowA])
        let allIDsBox = OptionalProbeBox(value: [cgWindowA, cgWindowB])
        let snapshot = cgSnapshot()
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "W")]),
        ])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { counters.noteCapture(); return snapshot },
            onScreenWindowIDsProvider: { counters.noteProbe(); return onScreenBox.value },
            allWindowIDsProvider: { counters.noteAllIDsProbe(); return allIDsBox.value },
            eventAXAsyncEnabled: true,
            cgSnapshotReuseEnabled: true,
            titleCGReuseEnabled: true,
            uptimeProvider: { 1000 }
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, 1)

        // CGWindowListCreate returns NULL twice in a row on title events -> both capture fresh.
        allIDsBox.value = nil
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 2)
        XCTAssertNil(tracker.cgAllWindowIDsCacheForTesting())

        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 3)
        // Fresh capture primes cached all-layer IDs directly from the full table, so once
        // CGWindowListCreate recovers, the next title event can reuse immediately; while it
        // still returns nil, a third title event must still capture fresh.
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 4)
        XCTAssertNil(tracker.cgAllWindowIDsCacheForTesting())

        // Restore allIDs and re-prime via title event, then fail onScreen probe twice in a row.
        allIDsBox.value = [cgWindowA, cgWindowB]
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 5)
        XCTAssertEqual(tracker.cgAllWindowIDsCacheForTesting(), [cgWindowA, cgWindowB])

        // Now recovered: title event reuses without capturing fresh.
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 5)

        onScreenBox.value = nil
        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, 6)
        XCTAssertNil(tracker.cgSnapshotCacheForTesting())

        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, 7)
    }

    /// Kill switch `DOCK_TITLE_CG_REUSE=0`: title events never call the all-IDs probe, observer
    /// does not subscribe move/resize notifications, and quiet polling reuse keeps working.
    func testTitleReuseDisabledSkipsAllIDsProbeAndMoveResizeSubscriptions() async {
        let counters = CGCallCounters()
        let tracker = makeCountingTracker(
            reuseEnabled: true,
            titleReuseEnabled: false,
            probeBox: ProbeBox(value: [cgWindowA]),
            allIDsBox: OptionalProbeBox(value: [cgWindowA, cgWindowB]),
            counters: counters
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)
        let observer = tracker.installWindowObserverForTesting(pid: pidA) { _, _ in .success }
        XCTAssertTrue(
            observer.registeredGeometryNotificationNames.isEmpty,
            "DOCK_TITLE_CG_REUSE=0 must not subscribe move/resize notifications"
        )

        await runEventRead(tracker) // primes cache (captures = 1)
        await runEventRead(tracker) // quiet poll still reuses (captures = 1)
        XCTAssertEqual(counters.captures, 1)
        XCTAssertEqual(counters.allIDsProbes, 0)

        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 2)
        XCTAssertEqual(counters.allIDsProbes, 0, "DOCK_TITLE_CG_REUSE=0 must never invoke all-window-IDs probe")
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().freshByReason[.titleEventSinceCacheDisabled], 1)

        // Master kill switch `DOCK_CG_SNAPSHOT_REUSE=0` must also disable move/resize subscriptions
        // even when `DOCK_TITLE_CG_REUSE` is left enabled.
        let masterOffTracker = makeCountingTracker(
            reuseEnabled: false,
            titleReuseEnabled: true,
            probeBox: ProbeBox(value: [cgWindowA]),
            allIDsBox: OptionalProbeBox(value: [cgWindowA]),
            counters: CGCallCounters()
        )
        masterOffTracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        let masterOffObserver = masterOffTracker.installWindowObserverForTesting(pid: pidA) { _, _ in .success }
        XCTAssertTrue(
            masterOffObserver.registeredGeometryNotificationNames.isEmpty,
            "DOCK_CG_SNAPSHOT_REUSE=0 must not subscribe move/resize notifications even when title reuse is on"
        )
    }

    /// Background geometry notification registration runs off the main thread on the dedicated
    /// geometry observer path, retries once on transient failure, and counts persistent failures.
    func testAppWindowObserverBackgroundGeometryRegistrationRetriesOnceAndCountsFailures() async {
        final class RegistrationRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var calls: [(name: String, isMainThread: Bool)] = []
            private var movedAttempts = 0

            func record(name: CFString) -> AXError {
                lock.lock()
                defer { lock.unlock() }
                let str = name as String
                calls.append((str, Thread.isMainThread))
                if str == (kAXWindowMovedNotification as String) {
                    movedAttempts += 1
                    return movedAttempts == 1 ? .cannotComplete : .success
                }
                // AXWindowResized fails both initial attempt and retry.
                return .cannotComplete
            }
        }

        let recorder = RegistrationRecorder()
        let observer = AppWindowObserver(
            pid: pidA,
            observeGeometryNotifications: true,
            geometryRegistrar: { _, _, name, _ in
                recorder.record(name: name)
            }
        )
        let start = ProcessInfo.processInfo.systemUptime
        observer.startGeometryRegistrationForTesting()
        await waitUntil { observer.geometryRegistrationCompleted }
        XCTAssertTrue(observer.geometryRegistrationCompleted)
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - start, 0.9)

        let movedCalls = recorder.calls.filter { $0.name == (kAXWindowMovedNotification as String) }
        let resizedCalls = recorder.calls.filter { $0.name == (kAXWindowResizedNotification as String) }
        XCTAssertEqual(movedCalls.count, 2, "transient failure on AXWindowMoved should retry once and succeed")
        XCTAssertEqual(resizedCalls.count, 2, "persistent failure on AXWindowResized should retry once then stop")
        XCTAssertTrue(recorder.calls.allSatisfy { !$0.isMainThread }, "geometry registration must run off the main thread")
        XCTAssertEqual(observer.geometryRegistrationFailureCount, 1, "only persistent failure should increment failure count")
        observer.stop()
    }

    func testStopDuringGeometryRegistrationPreventsAttachment() async {
        let started = expectation(description: "Registration in flight")
        let resume = DispatchSemaphore(value: 0)
        let observer = AppWindowObserver(pid: pidA, geometryRegistrar: { _, _, name, _ in
            if name as String == kAXWindowResizedNotification as String {
                started.fulfill()
                XCTAssertEqual(resume.wait(timeout: .now() + 3), .success)
            }
            return .success
        })
        observer.startGeometryRegistrationForTesting()
        await fulfillment(of: [started], timeout: 2)
        observer.stop()
        resume.signal()
        await observer.drainGeometryQueueForTesting()
        XCTAssertFalse(observer.geometryRegistrationCompleted)
        XCTAssertEqual(observer.geometryRegistrationFailureCount, 0)
    }

    /// Active `absentProbe` on a sibling hidden seat forces fresh capture on title events.
    func testActiveAbsentProbeForcesFreshCaptureOnTitleEvent() async {
        let counters = CGCallCounters()
        let hiddenID: CGWindowID = 99
        let snapshotBox = SnapshotBox(value: AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, hiddenID],
            onScreenWindowIDs: [cgWindowA],
            windowIDsByPID: [pidA: [cgWindowA, hiddenID]],
            alphaByWindowID: [cgWindowA: 1.0, hiddenID: 1.0]
        ))
        let tracker = makeCountingTracker(
            probeBox: ProbeBox(value: [cgWindowA]),
            allIDsBox: OptionalProbeBox(value: [cgWindowA, hiddenID]),
            counters: counters,
            snapshotBox: snapshotBox
        )
        var app = makeApp(pid: pidA, cgWindowID: cgWindowA)
        app.windowsByID[hiddenID] = WindowEntry(
            cgWindowID: hiddenID,
            token: "tabgrp-\(pidA)-s2",
            title: "HiddenPlayer",
            bounds: CGRect(x: 40, y: 40, width: 400, height: 300),
            isMinimized: false,
            isFocused: false,
            everSeenVisible: true,
            absentProbe: AbsentSeatProbeState(nextProbeUptime: 2000)
        )
        app.windowOrder.append(hiddenID)
        tracker.installFixtureForTesting(app)
        tracker.setObserverActiveForTesting(pid: pidA, active: true)
        tracker.setSubscribedElementForTesting(
            pid: pidA,
            cgWindowID: hiddenID,
            element: AXUIElementCreateApplication(pidA),
            instanceID: 42
        )

        await runEventRead(tracker)
        XCTAssertNotNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[hiddenID]?.absentProbe)

        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertEqual(counters.captures, 2)
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().freshByReason[.absentProbeActive], 1)
    }

    /// Shadow verification tracks explicit denominators, separates concurrent probe races from real
    /// mismatches, and counts transient `.optionAll` window churn.
    func testShadowModeTracksDenominatorsRacesRealMismatchesAndOptionAllChurn() async {
        let counters = CGCallCounters()
        let snapshotBox = SnapshotBox(value: cgSnapshot())
        let onScreenBox = ProbeBox(value: [cgWindowA])
        let allIDsBox = OptionalProbeBox(value: [cgWindowA, cgWindowB])
        let recheckBox = OptionalProbeBox(value: nil) // when non-nil, mutates allIDsBox right after shadow capture
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "W")]),
        ])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: {
                counters.noteCapture()
                let snap = snapshotBox.value
                if let nextAll = recheckBox.value {
                    allIDsBox.value = nextAll
                    recheckBox.value = nil
                }
                return snap
            },
            onScreenWindowIDsProvider: { counters.noteProbe(); return onScreenBox.value },
            allWindowIDsProvider: { counters.noteAllIDsProbe(); return allIDsBox.value },
            eventAXAsyncEnabled: true,
            cgSnapshotReuseEnabled: true,
            titleCGReuseEnabled: true,
            titleCGReuseShadowEnabled: true,
            uptimeProvider: { 1000 }
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker) // prime (captures = 1)
        XCTAssertEqual(counters.captures, 1)

        // 1. Clean title reuse hit with shadow verification -> 0 mismatches, 0 races.
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 2)
        var metrics = tracker.cgReuseMetricsForTesting()
        XCTAssertEqual(metrics.titleTriggeredReads, 1)
        XCTAssertEqual(metrics.titleTriggeredReused, 1)
        XCTAssertEqual(metrics.shadowCheckedTitle, 1)
        XCTAssertEqual(metrics.shadowRaceTotal, 0)
        XCTAssertEqual(metrics.shadowMismatchTotal, 0)

        // 2. Transient non-layer-0 window (999) appears in `.optionAll` -> counted as churn miss.
        allIDsBox.value = [cgWindowA, cgWindowB, 999]
        snapshotBox.value = AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB],
            onScreenWindowIDs: [cgWindowA, cgWindowB],
            windowIDsByPID: [pidA: [cgWindowA], pidB: [cgWindowB]],
            alphaByWindowID: [:],
            allLayerWindowIDs: [cgWindowA, cgWindowB, 999]
        )
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        metrics = tracker.cgReuseMetricsForTesting()
        XCTAssertEqual(metrics.allIDsChurnMissCount, 1)
        XCTAssertEqual(metrics.titleTriggeredReads, 2)

        // 3. Concurrent relevant-scoped change right after reuse decision (re-probe sees updated
        // pidA window 777 in `relevant`) -> classified as shadowRace with sample + reason.
        snapshotBox.value = AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB, 777],
            onScreenWindowIDs: [cgWindowA, cgWindowB],
            windowIDsByPID: [pidA: [cgWindowA, 777], pidB: [cgWindowB]],
            alphaByWindowID: [:],
            allLayerWindowIDs: [cgWindowA, cgWindowB, 999, 777]
        )
        recheckBox.value = [cgWindowA, cgWindowB, 999, 777]
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        metrics = tracker.cgReuseMetricsForTesting()
        XCTAssertEqual(metrics.shadowCheckedTitle, 2)
        XCTAssertEqual(metrics.shadowRaceTitle, 1)
        XCTAssertEqual(metrics.shadowRaceByReason[.allIDsRelevantChanged], 1)
        XCTAssertEqual(metrics.shadowRaceSamples.count, 1)
        XCTAssertEqual(metrics.shadowNeedsReviewTotal, 0)
        XCTAssertEqual(metrics.shadowMismatchTotal, 0)

        // 4. Unrelated app window (888, NOT in `relevant`) churns in global probes at the exact
        // same time as a real mismatch on pidA (555): re-probes are intersected with `relevant`,
        // so unrelated churn MUST NOT mask the real mismatch as `race`.
        allIDsBox.value = [cgWindowA, cgWindowB, 999]
        snapshotBox.value = AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB, 555],
            onScreenWindowIDs: [cgWindowA, cgWindowB],
            windowIDsByPID: [pidA: [cgWindowA, 555], pidB: [cgWindowB]],
            alphaByWindowID: [:],
            allLayerWindowIDs: [cgWindowA, cgWindowB, 999]
        )
        recheckBox.value = [cgWindowA, cgWindowB, 999, 888]
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        metrics = tracker.cgReuseMetricsForTesting()
        XCTAssertEqual(metrics.shadowCheckedTitle, 3)
        XCTAssertEqual(metrics.shadowRaceTitle, 1, "unrelated app churn outside relevant must NOT be classified as race")
        XCTAssertEqual(metrics.shadowNeedsReviewTotal, 0)
        XCTAssertEqual(metrics.shadowMismatchTitle, 1)
        XCTAssertFalse(metrics.shadowMismatchSamples.isEmpty)
    }

    /// When a shadow diff has no relevant-scoped probe or pid-geometry explanation and ONLY the
    /// global structural generation moved (e.g. an unrelated app event), classify it as
    /// `shadowNeedsReview` rather than silently washing it away as `shadowRace`.
    func testShadowModeGlobalStructuralOnlyChangeIsClassifiedAsNeedsReviewNotRace() async {
        let counters = CGCallCounters()
        let reader = MutableBatchReader(
            resultsByPID: [pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "W")])],
            blocksTimedReads: false
        )
        let snapshotBox = SnapshotBox(value: cgSnapshot())
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { counters.noteCapture(); return snapshotBox.value },
            onScreenWindowIDsProvider: { [cgWindowA] in counters.noteProbe(); return [cgWindowA] },
            allWindowIDsProvider: { [cgWindowA, cgWindowB] in counters.noteAllIDsProbe(); return [cgWindowA, cgWindowB] },
            eventAXAsyncEnabled: true,
            cgSnapshotReuseEnabled: true,
            titleCGReuseEnabled: true,
            titleCGReuseShadowEnabled: true,
            uptimeProvider: { 1000 }
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker) // prime cache
        XCTAssertEqual(counters.captures, 1)

        // Inject a real pidA divergence while blocking AX so we can bump global structural gen
        // mid-flight (simulating an unrelated app structural event) without changing relevant probes.
        snapshotBox.value = AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB, 666],
            onScreenWindowIDs: [cgWindowA, cgWindowB],
            windowIDsByPID: [pidA: [cgWindowA, 666], pidB: [cgWindowB]],
            alphaByWindowID: [:],
            allLayerWindowIDs: [cgWindowA, cgWindowB]
        )
        reader.setBlocking(true)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { reader.readCount == 2 }
        tracker.bumpCGEventGenerationForTesting()
        reader.setBlocking(false)
        reader.releaseOne()
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        let metrics = tracker.cgReuseMetricsForTesting()
        XCTAssertEqual(metrics.shadowCheckedTitle, 1)
        XCTAssertEqual(metrics.shadowRaceTotal, 0, "global-only structural bump must not be classified as race")
        XCTAssertEqual(metrics.shadowNeedsReviewTitle, 1)
        XCTAssertEqual(metrics.shadowNeedsReviewByReason[.globalStructuralGenChanged], 1)
        XCTAssertEqual(metrics.shadowNeedsReviewSamples.count, 1)
        XCTAssertEqual(metrics.shadowMismatchTotal, 0)
    }

    // MARK: - Fixtures

    /// 关窗口事件必须走限时后台读，不能在主 actor 上触发不限时读（被关窗口的 App 卡住时主线程会冻 ~12s）。
    func testWindowDestroyedUsesTimedBackgroundReadNeverUntimedMainActorRead() async {
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .success([])])
        let emptyCG = AppTrackerCGWindowSnapshot(
            allWindowIDs: [], onScreenWindowIDs: [], windowIDsByPID: [:], alphaByWindowID: [:]
        )
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { emptyCG },
            eventAXAsyncEnabled: true
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))

        tracker.destroyForTesting(pid: pidA, cgWindowID: cgWindowA)

        XCTAssertEqual(reader.untimedReadCount, 0, "destroy 处理器不得在主 actor 上做不限时 AX 读")
        XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: pidA))
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(reader.readCount, 1)
        XCTAssertEqual(reader.untimedReadCount, 0)
        // AX 空 + CG 全列表已无该窗口 → 座位真删。
        XCTAssertNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA])
    }

    /// A window is ordered out (destroy notification, still in CG) and, before its follow-up read
    /// lands, another window of the same app is minimized. The minimize invalidates the in-flight
    /// read; a fresh read must still follow, or the destroy's 3s tombstone expires unreconciled and
    /// the hidden window's seat is held for the app's lifetime.
    func testMinimizeDuringDestroyFollowUpReadStillReconcilesTheDestroy() async {
        let hidden: CGWindowID = 91
        let minimized: CGWindowID = 92
        let reader = PeriodicBatchReader(
            resultsByPID: [pidA: .success([makeSnapshot(pid: pidA, cgWindowID: minimized, title: "Other")])],
            blocksTimedReads: true
        )
        let bothInCG = AppTrackerCGWindowSnapshot(
            allWindowIDs: [hidden, minimized],
            onScreenWindowIDs: [minimized],
            windowIDsByPID: [pidA: [hidden, minimized]],
            alphaByWindowID: [:]
        )
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { bothInCG },
            eventAXAsyncEnabled: true
        )
        var app = makeApp(pid: pidA, cgWindowID: hidden)
        app.windowsByID[minimized] = WindowEntry(
            cgWindowID: minimized, token: "tabgrp-\(pidA)-s2", title: "Other",
            bounds: CGRect(x: 10, y: 20, width: 500, height: 400),
            isMinimized: false, isFocused: false, everSeenVisible: true
        )
        app.windowOrder.append(minimized)
        tracker.installFixtureForTesting(app)

        tracker.destroyForTesting(pid: pidA, cgWindowID: hidden)
        XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: pidA))
        tracker.minimizeForTesting(pid: pidA, cgWindowID: minimized)

        reader.releaseOne()   // the destroy's read lands as skipped (generation moved)
        await waitUntil { reader.readCount == 2 }
        reader.releaseOne()   // the follow-up read
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[hidden])
        XCTAssertNotNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[minimized])
    }

    func testIssueLogCountsOnlyLandedTimedPeriodicUnreadRoundsAndCleansUpPID() async throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("build/issue-log-tests/\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = IssueLog(directory: directory, enabled: true, schedulesTimer: false)
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .unread(.cannotComplete)])
        let tracker = AppTracker(issueLog: log, reader: reader, processProvider: BatchFixedProcessProvider(),
                                 eventAXAsyncEnabled: true)
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        for round in 1...6 {
            tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
            await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
            XCTAssertEqual(log.entries().count, round < 3 ? 0 : 1)
        }
        XCTAssertEqual(log.entries().first?.kind, .appUnreadable)
        XCTAssertEqual(log.entries().first?.count, 1)
        XCTAssertEqual(log.entries().first?.bundleID, "com.example.fixture\(pidA)")
        tracker.stop()
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        for round in 1...3 {
            tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
            await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
            XCTAssertEqual(log.entries().first?.count, round < 3 ? 1 : 2)
        }
        tracker.stop()
    }

    func testIssueLogFindsNewSeatInAlreadyTrackedProcessWithoutInventoryLog() async throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("build/issue-log-tests/\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = IssueLog(directory: directory, enabled: true, schedulesTimer: false)
        let inventory = WindowInventoryAnomalyLog(configuration: .init(enabled: false, directoryURL: directory,
                                                                      maxFileSize: 1024, archiveCount: 1))
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Private new window")])
        ])
        let tracker = AppTracker(inventoryLog: inventory, issueLog: log, reader: reader,
                                 processProvider: BatchFixedProcessProvider(), eventAXAsyncEnabled: true)
        var app = makeApp(pid: pidA, cgWindowID: cgWindowA)
        app.windowsByID = [:]
        app.windowOrder = []
        tracker.installFixtureForTesting(app)
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowOrder, [cgWindowA])
        XCTAssertEqual(log.entries().map(\.kind), [.seatCreatedBySweep])
        XCTAssertTrue(IssueList.rows(log.entries()).isEmpty)
        XCTAssertTrue(log.reportLines().first?.hasPrefix("observation ") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: inventory.currentFileURL.path))
        tracker.stop()
    }

    private func cgSnapshot() -> AppTrackerCGWindowSnapshot {
        AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB],
            onScreenWindowIDs: [cgWindowA, cgWindowB],
            windowIDsByPID: [pidA: [cgWindowA], pidB: [cgWindowB]],
            alphaByWindowID: [:]
        )
    }

    private func makeApp(pid: pid_t, cgWindowID: CGWindowID) -> AppEntry {
        let seat = WindowEntry(
            cgWindowID: cgWindowID,
            token: "tabgrp-\(pid)-s1",
            title: "Window",
            bounds: CGRect(x: 10, y: 20, width: 500, height: 400),
            isMinimized: false,
            isFocused: true,
            everSeenVisible: true
        )
        return AppEntry(
            pid: pid,
            bundleIdentifier: "com.example.fixture\(pid)",
            appName: "Fixture\(pid)",
            activationPolicy: .regular,
            executablePath: "/Applications/Fixture.app",
            windowsByID: [cgWindowID: seat],
            windowOrder: [cgWindowID],
            isHidden: false
        )
    }

    private func makeSnapshot(
        pid: pid_t,
        cgWindowID: CGWindowID,
        title: String,
        bounds: CGRect = CGRect(x: 10, y: 20, width: 500, height: 400),
        isMinimized: Bool = false
    ) -> AXWindowSnapshot {
        AXWindowSnapshot(
            pid: pid,
            cgWindowID: cgWindowID,
            titleRead: .value(title),
            bounds: bounds,
            role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String,
            isMinimized: isMinimized,
            isFocusedWindow: !isMinimized,
            element: AXUIElementCreateApplication(pid)
        )
    }

    private func waitUntil(
        timeoutNanoseconds: UInt64 = 2_000_000_000,
        _ condition: @escaping @MainActor () -> Bool
    ) async {
        let start = DispatchTime.now().uptimeNanoseconds
        while !condition(), DispatchTime.now().uptimeNanoseconds - start < timeoutNanoseconds {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }
}

/// 可注入按 pid 定制结果的限时读探针；可选在读中阻塞（模拟批读在途窗口）。
private final class PeriodicBatchReader: AppTrackerWindowReading, @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var count = 0
    private var untimedCount = 0
    private let resultsByPID: [pid_t: AXWindowReadResult]
    private let blocksTimedReads: Bool

    init(resultsByPID: [pid_t: AXWindowReadResult], blocksTimedReads: Bool = false) {
        self.resultsByPID = resultsByPID
        self.blocksTimedReads = blocksTimedReads
    }

    var readCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func releaseOne() {
        semaphore.signal()
    }

    func windows(forPID pid: pid_t) -> [AXWindowSnapshot] { [] }

    var untimedReadCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return untimedCount
    }

    func windowReadResult(forPID pid: pid_t) -> AXWindowReadResult {
        lock.lock()
        untimedCount += 1
        lock.unlock()
        return resultsByPID[pid] ?? .unread(.cannotComplete)
    }

    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval) -> AXWindowReadResult {
        lock.lock()
        count += 1
        lock.unlock()
        if blocksTimedReads { semaphore.wait() }
        return resultsByPID[pid] ?? .unread(.cannotComplete)
    }
}

private final class MutableBatchReader: AppTrackerWindowReading, @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var count = 0
    private var resultsByPID: [pid_t: AXWindowReadResult]
    private var blocksTimedReads: Bool

    init(resultsByPID: [pid_t: AXWindowReadResult], blocksTimedReads: Bool = false) {
        self.resultsByPID = resultsByPID
        self.blocksTimedReads = blocksTimedReads
    }

    var readCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func setResult(_ result: AXWindowReadResult, for pid: pid_t) {
        lock.lock()
        resultsByPID[pid] = result
        lock.unlock()
    }

    func setBlocking(_ blocking: Bool) {
        lock.lock()
        blocksTimedReads = blocking
        lock.unlock()
    }

    func releaseOne() {
        semaphore.signal()
    }

    func windows(forPID pid: pid_t) -> [AXWindowSnapshot] { [] }

    func windowReadResult(forPID pid: pid_t) -> AXWindowReadResult {
        lock.lock()
        defer { lock.unlock() }
        return resultsByPID[pid] ?? .unread(.cannotComplete)
    }

    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval) -> AXWindowReadResult {
        lock.lock()
        count += 1
        let shouldBlock = blocksTimedReads
        lock.unlock()
        if shouldBlock { semaphore.wait() }
        lock.lock()
        let result = resultsByPID[pid] ?? .unread(.cannotComplete)
        lock.unlock()
        return result
    }
}

private final class CGCallCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var captureCount = 0
    private var probeCount = 0
    private var allIDsProbeCount = 0

    func noteCapture() { lock.lock(); captureCount += 1; lock.unlock() }
    func noteProbe() { lock.lock(); probeCount += 1; lock.unlock() }
    func noteAllIDsProbe() { lock.lock(); allIDsProbeCount += 1; lock.unlock() }

    var captures: Int { lock.lock(); defer { lock.unlock() }; return captureCount }
    var probes: Int { lock.lock(); defer { lock.unlock() }; return probeCount }
    var allIDsProbes: Int { lock.lock(); defer { lock.unlock() }; return allIDsProbeCount }
}

private final class OptionalProbeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Set<CGWindowID>?

    init(value: Set<CGWindowID>?) { self.storage = value }

    var value: Set<CGWindowID>? {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}

private final class ProbeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Set<CGWindowID>

    init(value: Set<CGWindowID>) { self.storage = value }

    var value: Set<CGWindowID> {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}

private final class SnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: AppTrackerCGWindowSnapshot

    init(value: AppTrackerCGWindowSnapshot) { self.storage = value }

    var value: AppTrackerCGWindowSnapshot {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}

private final class UptimeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: TimeInterval

    init(value: TimeInterval) {
        self.storage = value
    }

    var value: TimeInterval {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}

private struct BatchFixedProcessProvider: AppTrackerProcessProviding {
    func isAlive(pid: pid_t) -> Bool { true }

    func identity(pid: pid_t, bundleID: String?) -> ScanAdmissionDecision.ProcessIdentity {
        ScanAdmissionDecision.ProcessIdentity(pid: pid, startTimeSec: 1, startTimeUsec: 2, bundleID: bundleID)
    }
}

private final class BatchMutableProcessProvider: AppTrackerProcessProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var generation: Int64 = 1

    func advanceGeneration() {
        lock.lock()
        generation += 1
        lock.unlock()
    }

    func isAlive(pid: pid_t) -> Bool { true }

    func identity(pid: pid_t, bundleID: String?) -> ScanAdmissionDecision.ProcessIdentity {
        lock.lock()
        let current = generation
        lock.unlock()
        return ScanAdmissionDecision.ProcessIdentity(
            pid: pid,
            startTimeSec: current,
            startTimeUsec: 0,
            bundleID: bundleID
        )
    }
}
