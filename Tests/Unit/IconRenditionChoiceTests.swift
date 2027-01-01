import AppKit
import XCTest

/// Which stored rendition feeds a chip's exact-pixel bitmap, and the stand-in used mid-drag.
final class IconRenditionChoiceTests: XCTestCase {
    private typealias Rendition = IconRenditionChoice.Rendition

    /// The system app-icon set after `AppIconResolver` drops the plated small @1x renditions.
    private let appIcon: [Rendition] = [
        .init(points: 16, pixels: 32), .init(points: 18, pixels: 36), .init(points: 24, pixels: 48),
        .init(points: 32, pixels: 64),
        .init(points: 128, pixels: 128), .init(points: 128, pixels: 256),
        .init(points: 256, pixels: 256), .init(points: 256, pixels: 512),
        .init(points: 512, pixels: 512), .init(points: 512, pixels: 1024),
        .init(points: 1024, pixels: 1024), .init(points: 1024, pixels: 2048),
    ]

    private func chosen(points: CGFloat, scale: CGFloat, in set: [Rendition]? = nil) -> Rendition? {
        let set = set ?? appIcon
        return IconRenditionChoice.sourceIndex(in: set, points: points, displayScale: scale).map { set[$0] }
    }

    func testPixelsRoundsTheTargetEdge() {
        XCTAssertEqual(IconRenditionChoice.pixels(points: 40 * 120 / 54, displayScale: 2), 178)
        XCTAssertEqual(IconRenditionChoice.pixels(points: 40 * 71 / 54, displayScale: 1), 53)
        XCTAssertEqual(IconRenditionChoice.pixels(points: 0, displayScale: 2), 1)
    }

    func testRetinaNativeSlotUsesThe128ptArtworkAt2x() {
        XCTAssertEqual(chosen(points: 40, scale: 2), Rendition(points: 128, pixels: 256))
    }

    func testRetinaTallestBarStillCoversInPixels() {
        // 88.89pt → 178px: 128pt@2x (256px) covers; 128pt@1x would be an upscale.
        XCTAssertEqual(chosen(points: 40 * 120 / 54, scale: 2), Rendition(points: 128, pixels: 256))
    }

    func testOneXDisplayUsesThe128ptArtworkAt1xNotTheSmallArtworkAt2x() {
        // The 发糊 case: 53px used to come from the 64px 32pt@2x rendition.
        XCTAssertEqual(chosen(points: 40 * 71 / 54, scale: 1), Rendition(points: 128, pixels: 128))
        XCTAssertEqual(chosen(points: 40 * 110 / 54, scale: 1), Rendition(points: 128, pixels: 128))
    }

    func testSmallTargetTakesTheSmallestCoveringArtworkEvenAtAnotherScale() {
        // Drawer capsule preview: the small @1x renditions are gone (plated), so the 18pt artwork
        // comes from its @2x rendition on a 1x display too.
        XCTAssertEqual(chosen(points: 18, scale: 1), Rendition(points: 18, pixels: 36))
        XCTAssertEqual(chosen(points: 18, scale: 2), Rendition(points: 18, pixels: 36))
        // 24pt on 1x: the 24pt@2x rendition, not the 32pt one.
        XCTAssertEqual(chosen(points: 24, scale: 1), Rendition(points: 24, pixels: 48))
    }

    func testNothingCoversFallsBackToTheLargestRendition() {
        XCTAssertEqual(chosen(points: 2000, scale: 2), Rendition(points: 1024, pixels: 2048))
        XCTAssertEqual(chosen(points: 40, scale: 2, in: [.init(points: 32, pixels: 32)]), Rendition(points: 32, pixels: 32))
    }

    func testEmptyListHasNoSource() {
        XCTAssertNil(IconRenditionChoice.sourceIndex(in: [], points: 40, displayScale: 2))
    }

    func testStandInPrefersTheSmallestRenderedSizeThatCovers() {
        XCTAssertEqual(IconRenditionChoice.standInPixels(rendered: [80, 105, 178], target: 150), 178)
        XCTAssertEqual(IconRenditionChoice.standInPixels(rendered: [80, 105, 178], target: 90), 105)
        XCTAssertEqual(IconRenditionChoice.standInPixels(rendered: [80, 105, 178], target: 200), 178)
        XCTAssertNil(IconRenditionChoice.standInPixels(rendered: [], target: 90))
    }

    // MARK: - DrawerIconPrewarmPlan

    func testPrewarmTargetScalesDeduplicatesSortsDescendingAndFiltersInvalid() {
        XCTAssertEqual(DrawerIconPrewarmPlan.targetScales(connectedScales: [1.0, 2.0, 1.0, 2.0]), [2.0, 1.0])
        XCTAssertEqual(DrawerIconPrewarmPlan.targetScales(connectedScales: [1.0]), [1.0])
        XCTAssertEqual(DrawerIconPrewarmPlan.targetScales(connectedScales: [0, -1, .nan, .infinity]), [2.0])
        XCTAssertEqual(DrawerIconPrewarmPlan.targetScales(connectedScales: []), [2.0])
    }

    func testPrewarmOrderedUniqueBundleIDsPreservesOrderAndDropsEmpty() {
        XCTAssertEqual(
            DrawerIconPrewarmPlan.orderedUniqueBundleIDs(["", "com.a", "com.b", "com.a", "", "com.c"]),
            ["com.a", "com.b", "com.c"]
        )
    }

    // MARK: - IconBitmapCache LRU

    private func makeSyntheticIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 128, height: 128))
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 256,
            pixelsHigh: 256,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        rep.size = NSSize(width: 128, height: 128)
        image.addRepresentation(rep)
        return image
    }

    @MainActor
    func testBitmapCacheEvictsOnlyLeastRecentlyUsedEntryInsteadOfWipingAll() {
        let cache = IconBitmapCache(capacity: 3)
        let appearance = NSAppearance(named: .darkAqua)
        var sourceCalls = 0
        let load = { () -> NSImage in
            sourceCalls += 1
            return self.makeSyntheticIcon()
        }

        _ = cache.image(name: "a", points: 40, displayScale: 2, appearance: appearance, allowsRendering: true, source: load)
        _ = cache.image(name: "b", points: 40, displayScale: 2, appearance: appearance, allowsRendering: true, source: load)
        _ = cache.image(name: "c", points: 40, displayScale: 2, appearance: appearance, allowsRendering: true, source: load)
        XCTAssertEqual(cache.count, 3)
        XCTAssertEqual(sourceCalls, 3)

        // Touch "a" so "b" becomes the least recently used entry.
        _ = cache.image(name: "a", points: 40, displayScale: 2, appearance: appearance, allowsRendering: true, source: load)
        XCTAssertEqual(sourceCalls, 3)

        // Inserting "d" must evict only "b", keeping "a", "c", and "d".
        _ = cache.image(name: "d", points: 40, displayScale: 2, appearance: appearance, allowsRendering: true, source: load)
        XCTAssertEqual(cache.count, 3)
        XCTAssertEqual(cache.evictionCount, 1)
        XCTAssertEqual(sourceCalls, 4)
        XCTAssertTrue(cache.hasCached(name: "a", points: 40, displayScale: 2, appearance: appearance))
        XCTAssertFalse(cache.hasCached(name: "b", points: 40, displayScale: 2, appearance: appearance))
        XCTAssertTrue(cache.hasCached(name: "c", points: 40, displayScale: 2, appearance: appearance))
        XCTAssertTrue(cache.hasCached(name: "d", points: 40, displayScale: 2, appearance: appearance))
    }

    @MainActor
    func testBitmapCacheWarmLoadsSourceOnceAcrossScalesAndSkipsWhenCached() {
        let cache = IconBitmapCache(capacity: 16)
        let appearance = NSAppearance(named: .darkAqua)
        var sourceCalls = 0

        cache.warm(name: "com.test.app", points: 76, displayScales: [2.0, 1.0], appearance: appearance) {
            sourceCalls += 1
            return self.makeSyntheticIcon()
        }
        XCTAssertEqual(sourceCalls, 1)
        XCTAssertEqual(cache.count, 2)
        XCTAssertTrue(cache.hasCached(name: "com.test.app", points: 76, displayScale: 2.0, appearance: appearance))
        XCTAssertTrue(cache.hasCached(name: "com.test.app", points: 76, displayScale: 1.0, appearance: appearance))

        // A second warm call for the same scales must not invoke source at all.
        cache.warm(name: "com.test.app", points: 76, displayScales: [2.0, 1.0], appearance: appearance) {
            sourceCalls += 1
            return self.makeSyntheticIcon()
        }
        XCTAssertEqual(sourceCalls, 1)
    }

    @MainActor
    func testBitmapCacheStandInRespectsEvictionAndRemoveAll() {
        let cache = IconBitmapCache(capacity: 2)
        let appearance = NSAppearance(named: .aqua)
        var sourceCalls = 0
        let load = { () -> NSImage in
            sourceCalls += 1
            return self.makeSyntheticIcon()
        }

        _ = cache.image(name: "a", points: 40, displayScale: 2, appearance: appearance, allowsRendering: true, source: load)
        // Height drag (allowsRendering: false) reuses the cached 80px bitmap without calling source.
        _ = cache.image(name: "a", points: 36, displayScale: 2, appearance: appearance, allowsRendering: false, source: load)
        XCTAssertEqual(sourceCalls, 1)

        // Evict "a" by inserting two other entries; requesting a stand-in for "a" must then render cleanly.
        _ = cache.image(name: "b", points: 40, displayScale: 2, appearance: appearance, allowsRendering: true, source: load)
        _ = cache.image(name: "c", points: 40, displayScale: 2, appearance: appearance, allowsRendering: true, source: load)
        XCTAssertFalse(cache.hasCached(name: "a", points: 40, displayScale: 2, appearance: appearance))
        _ = cache.image(name: "a", points: 36, displayScale: 2, appearance: appearance, allowsRendering: false, source: load)
        XCTAssertEqual(sourceCalls, 4)

        cache.removeAll(name: "a")
        XCTAssertFalse(cache.hasCached(name: "a", points: 36, displayScale: 2, appearance: appearance))
        XCTAssertTrue(cache.hasCached(name: "c", points: 40, displayScale: 2, appearance: appearance))
    }

    // MARK: - AppIconBitmapStore Stale-Bitmap Invalidation

    private func makeStamp(inode: UInt64, modSec: Int) -> AppIconStamp {
        AppIconStamp(
            bundleInode: inode,
            bundleChangeSeconds: modSec,
            bundleChangeNanoseconds: 0,
            infoPlistExists: true,
            infoPlistInode: inode + 1,
            infoPlistModificationSeconds: modSec,
            infoPlistModificationNanoseconds: 0
        )
    }

    @MainActor
    func testOtherSizeBitmapsClearedWhenAppPathOrStampChanges() {
        let appearance = NSAppearance(named: .darkAqua)
        let bundleID = "com.test.moved"
        var activePath: String? = "/Applications/Old.app"
        var existingPaths: Set<String> = ["/Applications/Old.app"]
        var stamps: [String: AppIconStamp] = ["/Applications/Old.app": makeStamp(inode: 10, modSec: 100)]
        var invalidations = 0

        let store = AppIconBitmapStore(
            bitmaps: IconBitmapCache(capacity: 16),
            resolvePath: { _ in activePath },
            fileExists: { existingPaths.contains($0) },
            stampAtPath: { stamps[$0] },
            loadFileIcon: { _ in self.makeSyntheticIcon() },
            loadGenericIcon: { self.makeSyntheticIcon() },
            onStaleBitmapsInvalidated: { invalidations += 1 }
        )

        // Initial bar-size render caches 40pt@2x and records Old.app metadata.
        _ = store.image(for: bundleID, points: 40, displayScale: 2, appearance: appearance, allowsRendering: true)
        XCTAssertTrue(store.bitmaps.hasCached(name: bundleID, points: 40, displayScale: 2, appearance: appearance))
        XCTAssertEqual(invalidations, 0)

        // App moves to a new path; requesting drawer size 76pt@2x must evict the stale 40pt@2x bitmap.
        activePath = "/Applications/New.app"
        existingPaths = ["/Applications/New.app"]
        stamps["/Applications/New.app"] = makeStamp(inode: 20, modSec: 200)

        _ = store.image(for: bundleID, points: 76, displayScale: 2, appearance: appearance, allowsRendering: true)
        XCTAssertFalse(store.bitmaps.hasCached(name: bundleID, points: 40, displayScale: 2, appearance: appearance))
        XCTAssertTrue(store.bitmaps.hasCached(name: bundleID, points: 76, displayScale: 2, appearance: appearance))
        XCTAssertEqual(store.metadata[bundleID]?.path, "/Applications/New.app")
        XCTAssertEqual(invalidations, 1)

        // App updates in place (same path, newer stamp); requesting 18pt@2x must evict the stale 76pt@2x bitmap.
        stamps["/Applications/New.app"] = makeStamp(inode: 20, modSec: 300)
        _ = store.image(for: bundleID, points: 18, displayScale: 2, appearance: appearance, allowsRendering: true)
        XCTAssertFalse(store.bitmaps.hasCached(name: bundleID, points: 76, displayScale: 2, appearance: appearance))
        XCTAssertTrue(store.bitmaps.hasCached(name: bundleID, points: 18, displayScale: 2, appearance: appearance))
        XCTAssertEqual(invalidations, 2)
    }

    @MainActor
    func testOtherSizeBitmapsClearedWhenGenericIconBecomesRealApp() {
        let appearance = NSAppearance(named: .darkAqua)
        let bundleID = "com.test.lateinstall"
        var activePath: String? = nil
        var existingPaths: Set<String> = []
        var stamps: [String: AppIconStamp] = [:]
        var invalidations = 0

        let store = AppIconBitmapStore(
            bitmaps: IconBitmapCache(capacity: 16),
            resolvePath: { _ in activePath },
            fileExists: { existingPaths.contains($0) },
            stampAtPath: { stamps[$0] },
            loadFileIcon: { _ in self.makeSyntheticIcon() },
            loadGenericIcon: { self.makeSyntheticIcon() },
            onStaleBitmapsInvalidated: { invalidations += 1 }
        )

        // First lookup cannot resolve the bundle, so a generic 40pt@2x bitmap is cached with nil path/stamp.
        _ = store.image(for: bundleID, points: 40, displayScale: 2, appearance: appearance, allowsRendering: true)
        XCTAssertTrue(store.bitmaps.hasCached(name: bundleID, points: 40, displayScale: 2, appearance: appearance))
        XCTAssertNil(store.metadata[bundleID]?.path)
        XCTAssertEqual(invalidations, 0)

        // Bundle later resolves to a real app; requesting 76pt@2x must evict the generic 40pt@2x bitmap.
        activePath = "/Applications/Real.app"
        existingPaths = ["/Applications/Real.app"]
        stamps["/Applications/Real.app"] = makeStamp(inode: 30, modSec: 400)

        _ = store.image(for: bundleID, points: 76, displayScale: 2, appearance: appearance, allowsRendering: true)
        XCTAssertFalse(store.bitmaps.hasCached(name: bundleID, points: 40, displayScale: 2, appearance: appearance))
        XCTAssertTrue(store.bitmaps.hasCached(name: bundleID, points: 76, displayScale: 2, appearance: appearance))
        XCTAssertEqual(store.metadata[bundleID]?.path, "/Applications/Real.app")
        XCTAssertEqual(invalidations, 1)
    }
}
