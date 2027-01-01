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

    // MARK: - Item 2: Title-Only CG Reuse (DOCK_TITLE_CG_REUSE)

    /// Consecutive title changes with unchanged structure reuse the cached CG table within 2s
    /// and still land every single title update (never drops or merges titles).
    func testTitleChangesReuseCachedCGWithinTTLAndLandEveryTitle() async {
        let counters = CGCallCounters()
        let reader = MutableBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Initial")]),
        ])
        let uptime = UptimeBox(value: 1000.0)
        let tracker = makeCountingTracker(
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

        for (step, dt) in [(1, 0.4), (2, 0.9), (3, 1.5)] {
            uptime.value = 1000.0 + dt
            reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Title-\(step)")]), for: pidA)
            tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
            await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
            XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.title, "Title-\(step)")
        }

        XCTAssertEqual(counters.captures, 1, "all 3 title updates within 2s must reuse the single cached capture")
        let metrics = tracker.cgReuseMetricsForTesting()
        XCTAssertEqual(metrics.reusedTitle, 3)
        XCTAssertEqual(metrics.titleProbeAttempts, 3)
        XCTAssertEqual(tracker.cgSnapshotCacheForTesting()?.atUptime, 1000.0, "reuse hits must not extend cache TTL")
    }

    /// Pitfall 4: 2s cache TTL is measured strictly from the last REAL full capture; consecutive
    /// title-reuse hits never renew it.
    func testTitleReuseNeverExtendsTwoSecondTTL() async {
        let counters = CGCallCounters()
        let reader = MutableBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "T0")]),
        ])
        let uptime = UptimeBox(value: 1000.0)
        let tracker = makeCountingTracker(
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

        // At 1002.05 (2.05s since real capture, even though last reuse was only 0.25s ago): MUST recapture.
        uptime.value = 1002.05
        reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "T4")]), for: pidA)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertEqual(counters.captures, 2)
        XCTAssertEqual(tracker.cgSnapshotCacheForTesting()?.atUptime, 1002.05)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.title, "T4")
    }

    /// Pitfall 2 (deterministic): Native tab switch disguised as a rename.
    /// All-window-IDs set stays identical ([10, 11]), ONLY title and on-screen ID change (10 -> 11),
    /// and ONLY a titleChanged notification fires. On-screen probe catches it -> fresh capture,
    /// seat token preserved, activeCgID transitions 10 -> 11, and 10 enters formerCgIDs.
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

        await runEventRead(tracker) // primes cache with tabA on-screen, tabB in shadow pool
        XCTAssertEqual(counters.captures, 1)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.shadowTabCgIDs, [tabB])

        // Native tab switch: allIDs UNCHANGED ([10, 11]), on-screen switches [10] -> [11],
        // AX now lists tabB at the same frame, and app only emits titleChanged!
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
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().freshByReason[.onScreenProbeChanged], 1)
    }

    /// Background tab created (off-screen, only all-window-IDs changes) followed by immediate minimize:
    /// all-IDs probe catches the new background tab during the title event, fresh capture feeds it into
    /// shadowTabCgIDs, and the subsequent minimize folds both tabs into 1 card (no split).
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

        // Background tab opens off-screen: onScreen stays [tabA], allIDs grows to [tabA, bgTab].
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

        // Immediate minimize: AX exposes both tabs with isMinimized = true (different stale frame on bgTab).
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

    /// Background tab closed: all-IDs probe shrinks while on-screen probe stays unchanged -> fresh capture
    /// removes it from shadowTabCgIDs.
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

        // Close background tab: allIDs shrinks [tabA, bgTab] -> [tabA]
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

    /// Pitfall 3: Focus event followed by title event during an in-flight read must still force fresh
    /// capture (structural generation + structural-priority coalescing, never fooled by trailing `.titleChanged`).
    func testFocusThenTitleBurstDuringInFlightReadStillCapturesFresh() async {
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

        await runEventRead(tracker) // primes cache
        XCTAssertEqual(counters.captures, 1)

        // Block next read, kick off title read, then send focusChanged followed by titleChanged mid-flight.
        reader.setBlocking(true)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { reader.readCount == 2 }

        tracker.focusChangedForTesting(pid: pidA)
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)

        // Release first (in-flight) read; trailing read starts and MUST capture fresh.
        reader.setBlocking(false)
        reader.releaseOne()
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertEqual(counters.captures, 2, "structural focus event coalesced with title event must force fresh capture")
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().freshByReason[.structuralEventSinceCache], 1)
    }

    /// Pitfall 3 (generation sampled BEFORE capture): a structural event arriving while a fresh
    /// capture is in flight leaves the newly primed cache's generation behind, so the next read
    /// must capture fresh instead of assuming the mid-capture change was included.
    func testStructuralEventMidFreshCaptureInvalidatesNewlyPrimedCache() async {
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

        // Start initial fresh capture (mints ticket with structuralGen = 0)
        tracker.scheduleEventReadForTesting(pid: pidA, source: .frontmostPoll)
        await waitUntil { reader.readCount == 1 }

        // Mid-capture structural event (window moved/resized) bumps structuralGen to 1 WITHOUT scheduling a trailing read
        tracker.windowMovedForTesting(pid: pidA)

        // Release the initial fresh capture; it caches structuralGen = 0 (pre-capture), NOT 1.
        reader.setBlocking(false)
        reader.releaseOne()
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 1)

        // Next title event sees cached structuralGen(0) != current(1) -> MUST capture fresh!
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 2)
    }

    /// Pitfall 1 (bounds gap): Window moved, resized, display topology changed, or Space switched
    /// all bump structural generation; AND even without a move notification, AX bounds drift on a
    /// cross-display drag forces fresh capture and immediately updates displayUUID (no 2s lag).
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

        // 1. Notification-driven: windowMoved, windowResized, screenParametersChanged, activeSpaceChanged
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

        // 2. Even WITHOUT any move notification (e.g. app suppressed AXWindowMoved), dragging window
        // to DISP-RIGHT changes AX bounds while all IDs & on-screen IDs stay identical -> must capture
        // fresh via axBoundsChanged and immediately attribute displayUUID to DISP-RIGHT!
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

        await runEventRead(tracker) // primes cache with cgWindowB alpha == 0 -> filtered out
        XCTAssertNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowB])
        XCTAssertEqual(counters.captures, 1)

        // cgWindowB fades in to alpha 1.0 while off-screen/same probes; title event fires.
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

    /// Probe failure (`nil` / `NULL` from CGWindowListCreate or CGWindowListCopyWindowInfo) must
    /// immediately fall back to fresh capture, including consecutive `nil` failures.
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

        await runEventRead(tracker) // primes cache
        XCTAssertEqual(counters.captures, 1)

        // 1. CGWindowListCreate returns NULL (nil) twice in a row on title events -> both capture fresh
        allIDsBox.value = nil
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 2)
        XCTAssertNil(tracker.cgAllWindowIDsCacheForTesting())

        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 3)

        // 2. Restore allIDs and re-prime via title event (cachedAllWindowIDs was nil), then break
        // onScreen probe twice in a row -> both capture fresh (never nil == nil)
        allIDsBox.value = [cgWindowA, cgWindowB]
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 4)
        XCTAssertEqual(tracker.cgAllWindowIDsCacheForTesting(), [cgWindowA, cgWindowB])

        onScreenBox.value = nil
        await runEventRead(tracker) // probe fails -> captures = 5, invalidates cache
        XCTAssertEqual(counters.captures, 5)
        XCTAssertNil(tracker.cgSnapshotCacheForTesting())

        await runEventRead(tracker) // consecutive probe failure -> captures = 6
        XCTAssertEqual(counters.captures, 6)
    }

    /// Kill switch `DOCK_TITLE_CG_REUSE=0`: every title event captures fresh and never calls the
    /// raw all-IDs probe, while quiet frontmost polls still reuse normally.
    func testTitleReuseKillSwitchForcesFreshOnTitleAndSkipsAllIDsProbe() async {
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

        await runEventRead(tracker) // primes cache (captures = 1)
        await runEventRead(tracker) // quiet poll still reuses! (captures = 1)
        XCTAssertEqual(counters.captures, 1)
        XCTAssertEqual(counters.allIDsProbes, 0)

        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 2)
        XCTAssertEqual(counters.allIDsProbes, 0, "DOCK_TITLE_CG_REUSE=0 must never invoke all-window-IDs probe")
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().freshByReason[.titleEventSinceCacheDisabled], 1)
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

        await runEventRead(tracker) // primes cache (captures = 1); hiddenID keeps its absentProbe
        XCTAssertNotNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[hiddenID]?.absentProbe)

        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertEqual(counters.captures, 2)
        XCTAssertEqual(tracker.cgReuseMetricsForTesting().freshByReason[.absentProbeActive], 1)
    }

    /// Pitfalls 5 & 6: Shadow verification mode counts explicit denominators and detects divergence,
    /// while staying off by default; transient `.optionAll` window churn increments `allIDsChurnMissCount`.
    func testShadowModeCountsDenominatorsAndDetectsDivergenceAndChurnMetricTracksOptionAll() async {
        let counters = CGCallCounters()
        let snapshotBox = SnapshotBox(value: cgSnapshot())
        let allIDsBox = OptionalProbeBox(value: [cgWindowA, cgWindowB])
        let tracker = makeCountingTracker(
            shadowEnabled: true,
            probeBox: ProbeBox(value: [cgWindowA]),
            allIDsBox: allIDsBox,
            counters: counters,
            snapshotBox: snapshotBox
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker) // prime (captures = 1)
        XCTAssertEqual(counters.captures, 1)

        // 1. Clean title reuse hit with shadow check -> extra shadow capture runs, 0 mismatches
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(counters.captures, 2, "shadow mode takes one verification capture per reuse hit")
        var metrics = tracker.cgReuseMetricsForTesting()
        XCTAssertEqual(metrics.reusedTitle, 1)
        XCTAssertEqual(metrics.shadowCheckedTitle, 1)
        XCTAssertEqual(metrics.shadowMismatchTotal, 0)

        // 2. Transient non-layer-0 menu/tooltip window appears in `.optionAll` (ID 999) while
        // on-screen layer-0 probe is unchanged -> recorded as allWindowIDsProbeChanged churn miss
        allIDsBox.value = [cgWindowA, cgWindowB, 999]
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        metrics = tracker.cgReuseMetricsForTesting()
        XCTAssertEqual(metrics.allIDsChurnMissCount, 1)
        XCTAssertEqual(metrics.titleProbeAttempts, 2)

        // 3. Synthetic hidden divergence during a reuse hit -> shadow mode catches and counts mismatch
        snapshotBox.value = AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB, 555],
            onScreenWindowIDs: [cgWindowA, cgWindowB],
            windowIDsByPID: [pidA: [cgWindowA, 555], pidB: [cgWindowB]],
            alphaByWindowID: [:]
        )
        tracker.titleChangedForTesting(pid: pidA, cgWindowID: cgWindowA)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        metrics = tracker.cgReuseMetricsForTesting()
        XCTAssertEqual(metrics.shadowCheckedTitle, 2)
        XCTAssertEqual(metrics.shadowMismatchTitle, 1)
        XCTAssertFalse(metrics.shadowMismatchSamples.isEmpty)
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
