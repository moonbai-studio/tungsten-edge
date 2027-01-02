import CoreGraphics
import XCTest

final class CGWindowSnapshotTests: XCTestCase {
    func testParseSeparatesAllAndOnScreenLayerZeroWindows() {
        let snapshot = AppTrackerCGWindowSnapshot.parse([
            windowInfo(id: 11, layer: 0, isOnScreen: true, pid: 100),
            windowInfo(id: 12, layer: 0, isOnScreen: false, pid: 100),
            windowInfo(id: 13, layer: 1, isOnScreen: true, pid: 100),
        ])

        XCTAssertEqual(snapshot.allWindowIDs, [11, 12])
        XCTAssertEqual(snapshot.onScreenWindowIDs, [11])
    }

    func testParseGroupsLayerZeroWindowsByOwnerPID() {
        let snapshot = AppTrackerCGWindowSnapshot.parse([
            windowInfo(id: 11, layer: 0, isOnScreen: true, pid: 100),
            windowInfo(id: 12, layer: 0, isOnScreen: false, pid: 100),
            windowInfo(id: 21, layer: 0, isOnScreen: false, pid: 200),
            windowInfo(id: 22, layer: 1, isOnScreen: true, pid: 200),   // 非 layer 0 不进映射
            windowInfo(id: 31, layer: 0, isOnScreen: false, pid: nil),  // 缺 pid 只进全集
        ])

        XCTAssertEqual(snapshot.windowIDsByPID[100], [11, 12])
        XCTAssertEqual(snapshot.windowIDsByPID[200], [21])
        XCTAssertEqual(snapshot.allWindowIDs, [11, 12, 21, 31])
    }

    func testParseCapturesAlphaByLayerZeroWindowID() {
        let snapshot = AppTrackerCGWindowSnapshot.parse([
            windowInfo(id: 11, layer: 0, isOnScreen: true, pid: 100, alpha: 1),
            windowInfo(id: 12, layer: 0, isOnScreen: false, pid: 100, alpha: 0),
            windowInfo(id: 13, layer: 0, isOnScreen: false, pid: 100, alpha: nil),
            windowInfo(id: 14, layer: 1, isOnScreen: true, pid: 100, alpha: 0.5),
        ])

        XCTAssertEqual(snapshot.alphaByWindowID, [11: 1, 12: 0])
    }

    /// 多屏 ④ 的 tick 遍历靠 `kCGWindowBounds`；只收 layer-0、缺 bounds 的不进映射。
    func testParseCapturesBoundsByLayerZeroWindowID() {
        let rect = CGRect(x: 1200, y: 40, width: 800, height: 600)
        let snapshot = AppTrackerCGWindowSnapshot.parse([
            windowInfo(id: 11, layer: 0, isOnScreen: true, pid: 100, bounds: rect),
            windowInfo(id: 12, layer: 0, isOnScreen: false, pid: 100, bounds: nil),
            windowInfo(id: 13, layer: 1, isOnScreen: true, pid: 100, bounds: rect),
        ])

        XCTAssertEqual(snapshot.boundsByWindowID, [11: rect])
        XCTAssertTrue(AppTrackerCGWindowSnapshot.failed.boundsByWindowID.isEmpty)
    }

    func testParseTreatsMissingOnScreenFlagAsNotOnScreen() {
        let snapshot = AppTrackerCGWindowSnapshot.parse([
            windowInfo(id: 21, layer: 0, isOnScreen: nil, pid: 100),
        ])

        XCTAssertEqual(snapshot.allWindowIDs, [21])
        XCTAssertTrue(snapshot.onScreenWindowIDs.isEmpty)
    }

    func testParseIgnoresMalformedEntriesAndHandlesEmptyInput() {
        let malformed: [[String: Any]] = [
            [kCGWindowLayer as String: 0],
            [kCGWindowNumber as String: 31],
            [kCGWindowLayer as String: "0", kCGWindowNumber as String: 32],
        ]

        let empty = AppTrackerCGWindowSnapshot(
            allWindowIDs: [],
            onScreenWindowIDs: [],
            windowIDsByPID: [:],
            alphaByWindowID: [:]
        )
        XCTAssertEqual(AppTrackerCGWindowSnapshot.parse(malformed), empty)
        XCTAssertEqual(AppTrackerCGWindowSnapshot.parse([]), empty)
    }

    func testParseNeverMarksCaptureFailed() {
        XCTAssertFalse(AppTrackerCGWindowSnapshot.parse([]).captureFailed)
        XCTAssertFalse(AppTrackerCGWindowSnapshot.parse([
            windowInfo(id: 11, layer: 0, isOnScreen: true, pid: 100),
        ]).captureFailed)
    }

    func testFailedFactoryIsEmptyAndMarksCaptureFailed() {
        let failed = AppTrackerCGWindowSnapshot.failed
        XCTAssertTrue(failed.captureFailed)
        XCTAssertTrue(failed.allWindowIDs.isEmpty)
        XCTAssertTrue(failed.onScreenWindowIDs.isEmpty)
        XCTAssertTrue(failed.windowIDsByPID.isEmpty)
        XCTAssertTrue(failed.alphaByWindowID.isEmpty)
    }

    /// Desktop-layer windows (widgets) feed only the veto set; every layer-0 field ignores them.
    func testParseCollectsBelowNormalLayerWindowIDsSeparately() {
        let rect = CGRect(x: 16, y: 30, width: 344, height: 359)
        let snapshot = AppTrackerCGWindowSnapshot.parse([
            windowInfo(id: 11, layer: 0, isOnScreen: true, pid: 100, alpha: 1, bounds: rect),
            windowInfo(id: 12, layer: -20, isOnScreen: true, pid: 100, alpha: 1, bounds: rect),
            windowInfo(id: 13, layer: 3, isOnScreen: true, pid: 100, alpha: 1, bounds: rect),
        ])

        XCTAssertEqual(snapshot.belowNormalLayerWindowIDs, [12])
        XCTAssertEqual(snapshot.allWindowIDs, [11])
        XCTAssertEqual(snapshot.onScreenWindowIDs, [11])
        XCTAssertEqual(snapshot.windowIDsByPID, [100: [11]])
        XCTAssertEqual(snapshot.alphaByWindowID, [11: 1])
        XCTAssertEqual(snapshot.boundsByWindowID, [11: rect])
        XCTAssertTrue(AppTrackerCGWindowSnapshot.failed.belowNormalLayerWindowIDs.isEmpty)
    }

    func testFailedDiffersFromGenuinelyEmptyCapture() {
        XCTAssertNotEqual(AppTrackerCGWindowSnapshot.failed, AppTrackerCGWindowSnapshot.parse([]))
    }

    func testCFParseMatchesSwiftParseForSyntheticWindowList() throws {
        let rect = CGRect(x: -350.5, y: 25, width: 800.5, height: 600)
        let rows: [[String: Any]] = [
            windowInfo(id: 11, layer: 0, isOnScreen: true, pid: 100, alpha: 0.25, bounds: rect),
            [
                kCGWindowNumber as String: 12,
                kCGWindowLayer as String: 0,
                kCGWindowIsOnscreen as String: NSNumber(value: 1.0),
                kCGWindowOwnerPID as String: "100",
                kCGWindowAlpha as String: "0.5",
                kCGWindowBounds as String: ["X": "invalid", "Y": 25, "Width": 100, "Height": 100],
            ],
            [
                kCGWindowNumber as String: 13,
                kCGWindowLayer as String: 0,
                kCGWindowIsOnscreen as String: NSNumber(value: 2),
                kCGWindowOwnerPID as String: NSNumber(value: 99.5),
                kCGWindowAlpha as String: false,
                kCGWindowBounds as String: "invalid",
            ],
            windowInfo(id: 14, layer: 0, isOnScreen: false, pid: 101),
            windowInfo(id: 15, layer: 0, isOnScreen: nil, pid: nil),
            windowInfo(id: 21, layer: -3, isOnScreen: true, pid: 100, alpha: 1, bounds: rect),
            windowInfo(id: 22, layer: 3, isOnScreen: true, pid: 100),
            [kCGWindowLayer as String: 0],
            [kCGWindowNumber as String: 23, kCGWindowIsOnscreen as String: true],
            [kCGWindowNumber as String: 24, kCGWindowLayer as String: 0.25],
            [kCGWindowNumber as String: "25", kCGWindowLayer as String: 0],
            [kCGWindowNumber as String: -1, kCGWindowLayer as String: 0],
            [kCGWindowNumber as String: UInt64(UInt32.max) + 1, kCGWindowLayer as String: 0],
            [
                kCGWindowNumber as String: 16,
                kCGWindowLayer as String: 0,
                kCGWindowOwnerPID as String: Int64(Int32.max) + 1,
                kCGWindowBounds as String: ["X": 3],
            ],
        ]
        let list = NSArray(array: rows.map { $0 as NSDictionary }) as CFArray
        try assertCFParseMatchesSwiftParse(list)

        let snapshot = AppTrackerCGWindowSnapshot.parse(cgWindowInfo: list, includeDiagnosticDetails: true)
        XCTAssertEqual(snapshot.allWindowIDs, [11, 12, 13, 14, 15, 16])
        XCTAssertEqual(snapshot.onScreenWindowIDs, [11, 12])
        XCTAssertEqual(snapshot.belowNormalLayerWindowIDs, [21])
        XCTAssertEqual(snapshot.diagnosticOnScreenWindowIDs, [11, 12, 21, 22, 23])
        XCTAssertEqual(snapshot.layerByWindowID, [11: 0, 12: 0, 13: 0, 14: 0, 15: 0, 16: 0, 21: -3, 22: 3])
        XCTAssertEqual(snapshot.windowIDsByPID, [100: [11], 101: [14]])
        XCTAssertEqual(snapshot.alphaByWindowID, [11: 0.25, 13: 0])
        XCTAssertEqual(snapshot.boundsByWindowID, [11: rect])
    }

    func testCFParseDistinguishesEmptyAndFailedCaptures() {
        let empty = NSArray() as CFArray
        XCTAssertEqual(AppTrackerCGWindowSnapshot.parse(cgWindowInfo: empty), AppTrackerCGWindowSnapshot.parse([]))
        XCTAssertEqual(AppTrackerCGWindowSnapshot.parse(cgWindowInfo: nil), .failed)
        XCTAssertEqual(AppTrackerCGWindowSnapshot.layerZeroWindowIDs(in: empty), [])
        XCTAssertEqual(AppTrackerCGWindowSnapshot.layerZeroWindowIDs(in: nil), [])
        XCTAssertEqual(AppTrackerCGWindowSnapshot.layerZeroWindowIDsOrNil(in: empty), [])
        XCTAssertNil(AppTrackerCGWindowSnapshot.layerZeroWindowIDsOrNil(in: nil))

        let validRow = windowInfo(id: 11, layer: 0, isOnScreen: true, pid: 100)
        let mixed = NSArray(array: [validRow, "invalid"] as [Any]) as CFArray
        XCTAssertNil(mixed as? [[String: Any]])
        XCTAssertEqual(AppTrackerCGWindowSnapshot.parse(cgWindowInfo: mixed), .failed)
        XCTAssertEqual(AppTrackerCGWindowSnapshot.layerZeroWindowIDs(in: mixed), [])
        XCTAssertNil(AppTrackerCGWindowSnapshot.layerZeroWindowIDsOrNil(in: mixed))
    }

    func testRawWindowIDExtractionUnpacksPointerIntegersHandlesNullAndHeapOverflow() throws {
        XCTAssertNil(AppTrackerCGWindowSnapshot.extractRawWindowIDs(from: nil))

        // Construct a non-retaining CFArray packed with raw integer CGWindowIDs as pointer
        // bit patterns, matching `CGWindowListCreate`'s undocumented non-CFNumber contract.
        var rawPointers: [UnsafeRawPointer?] = [101, 202, 303, 404, 505].map {
            UnsafeRawPointer(bitPattern: UInt($0))
        }
        var callbacks = CFArrayCallBacks(
            version: 0,
            retain: nil,
            release: nil,
            copyDescription: nil,
            equal: nil
        )
        let rawArray = rawPointers.withUnsafeMutableBufferPointer { buf in
            CFArrayCreate(kCFAllocatorDefault, buf.baseAddress, buf.count, &callbacks)
        }
        let array = try XCTUnwrap(rawArray)

        // Inline buffer path
        XCTAssertEqual(
            AppTrackerCGWindowSnapshot.extractRawWindowIDs(from: array, inlineCapacity: 16),
            [101, 202, 303, 404, 505]
        )
        // Heap overflow path (count > inlineCapacity) must return all IDs without truncation
        XCTAssertEqual(
            AppTrackerCGWindowSnapshot.extractRawWindowIDs(from: array, inlineCapacity: 2),
            [101, 202, 303, 404, 505]
        )

        // Empty raw array returns empty set (not nil)
        let emptyRaw = CFArrayCreate(kCFAllocatorDefault, nil, 0, &callbacks)
        XCTAssertEqual(AppTrackerCGWindowSnapshot.extractRawWindowIDs(from: emptyRaw), [])
    }

    func testCaptureAllRawWindowIDsMatchesFullWindowListOnLiveSession() throws {
        // Retry briefly to tolerate microsecond window churn between the two WindowServer calls.
        var matchedFullSet = false
        var lastRawCount = 0
        var lastFullCount = 0
        for _ in 0..<5 {
            guard let rawIDs = AppTrackerCGWindowSnapshot.captureAllRawWindowIDs(), !rawIDs.isEmpty else {
                throw XCTSkip("This test requires a WindowServer session with windows.")
            }
            let full = AppTrackerCGWindowSnapshot.capture()
            XCTAssertFalse(full.captureFailed)
            lastRawCount = rawIDs.count
            lastFullCount = full.allLayerWindowIDs.count
            if rawIDs == full.allLayerWindowIDs && full.allWindowIDs.isSubset(of: rawIDs) {
                matchedFullSet = true
                break
            }
        }
        XCTAssertTrue(
            matchedFullSet,
            "captureAllRawWindowIDs (\(lastRawCount)) should match full capture allLayerWindowIDs (\(lastFullCount))"
        )
    }

    func testCFParseMatchesSwiftParseForSystemWindowLists() throws {
        for options: CGWindowListOption in [.optionAll, [.optionOnScreenOnly, .excludeDesktopElements]] {
            guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID), CFArrayGetCount(list) > 0 else {
                throw XCTSkip("This test requires a WindowServer session with windows.")
            }
            try assertCFParseMatchesSwiftParse(list)
        }
    }

    private func assertCFParseMatchesSwiftParse(_ list: CFArray) throws {
        let rows = try XCTUnwrap(list as? [[String: Any]])
        for includeDetails in [false, true] {
            XCTAssertEqual(
                AppTrackerCGWindowSnapshot.parse(cgWindowInfo: list, includeDiagnosticDetails: includeDetails),
                AppTrackerCGWindowSnapshot.parse(rows, includeDiagnosticDetails: includeDetails)
            )
        }
        XCTAssertEqual(
            AppTrackerCGWindowSnapshot.layerZeroWindowIDs(in: list),
            AppTrackerCGWindowSnapshot.parse(rows).allWindowIDs
        )
    }

    private func windowInfo(
        id: Int,
        layer: Int,
        isOnScreen: Bool?,
        pid: Int?,
        alpha: Double? = nil,
        bounds: CGRect? = nil
    ) -> [String: Any] {
        var info: [String: Any] = [
            kCGWindowNumber as String: id,
            kCGWindowLayer as String: layer,
        ]
        if let isOnScreen {
            info[kCGWindowIsOnscreen as String] = isOnScreen
        }
        if let pid {
            info[kCGWindowOwnerPID as String] = pid
        }
        if let alpha {
            info[kCGWindowAlpha as String] = alpha
        }
        if let bounds {
            info[kCGWindowBounds as String] = bounds.dictionaryRepresentation
        }
        return info
    }
}
