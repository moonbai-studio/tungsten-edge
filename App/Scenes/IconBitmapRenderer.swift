import AppKit

/// Renders an icon at exactly the pixel size a chip draws it, so the layer shows it 1:1.
///
/// Handing SwiftUI the multi-representation `NSImage` lets it pick a rendition by pixel count and
/// have CoreAnimation scale it bilinearly: on a 1x display a 53px slot gets the 64px 32pt@2x
/// artwork downsampled 1.2× (soft — the 发糊 reports), and an image built from one `CGImage`
/// is minified from its full size in one bilinear step (aliased — the Trash 锯齿). Rendering
/// here picks the rendition the way IconServices does (`IconRenditionChoice`) and downsamples
/// with CoreGraphics' high-quality filter into an sRGB 8-bit bitmap (the icon sources are
/// extended-sRGB float; an 8-bit context in that space cannot be created, and vImage with no
/// colour space shifts the colours).
enum IconBitmapRenderer {
    /// `appearance` selects the rendition family (the Trash is always the light one); `nil`
    /// draws in the current appearance.
    static func render(_ source: NSImage, points: CGFloat, displayScale: CGFloat, appearance: NSAppearance?) -> NSImage? {
        // Drain the 64-bpp float IconServices CGImage and CGContext per icon instead of letting
        // a whole drawer layout pass pile up temporaries until the run-loop turn ends.
        autoreleasepool {
            let reps = source.representations
            let renditions = reps.map { IconRenditionChoice.Rendition(points: $0.size.width, pixels: $0.pixelsWide) }
            guard let index = IconRenditionChoice.sourceIndex(in: renditions, points: points, displayScale: displayScale) else {
                return nil
            }
            let rep = reps[index]
            let pixels = IconRenditionChoice.pixels(points: points, displayScale: displayScale)
            var proposed = CGRect(origin: .zero, size: rep.size)
            // The ctm hint makes an IconServices rep hand back its own bitmap instead of a 1x rasterization.
            let hints: [NSImageRep.HintKey: Any] = [.ctm: AffineTransform(scale: renditions[index].scale)]
            var sourceImage: CGImage?
            let draw = { sourceImage = rep.cgImage(forProposedRect: &proposed, context: nil, hints: hints) }
            if let appearance {
                appearance.performAsCurrentDrawingAppearance(draw)
            } else {
                draw()
            }
            guard let sourceImage,
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return nil
            }
            context.interpolationQuality = .high
            context.draw(sourceImage, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
            guard let bitmap = context.makeImage() else { return nil }
            // Point size = pixels / scale, not `points`: the layer rounds its bounds to the pixel grid
            // the same way, which is what keeps the mapping 1:1.
            let pointSize = NSSize(width: CGFloat(pixels) / displayScale, height: CGFloat(pixels) / displayScale)
            let image = NSImage(size: pointSize)
            let bitmapRep = NSBitmapImageRep(cgImage: bitmap)
            bitmapRep.size = pointSize
            image.addRepresentation(bitmapRep)
            return image
        }
    }
}

/// Rendered bitmaps per icon and pixel size, bounded by O(1) LRU eviction.
/// Never uses `NSCache` (`NSCache` evicts constantly and a render costs 1–5ms on every body pass)
/// and never wipes the whole dictionary on overflow (75+ drawer apps across 1x/2x and bar/capsule/drawer
/// sizes easily exceed 256 entries, so a cliff wipe thrashes every visible icon at once).
/// Main-thread only (SwiftUI body / bitmap snapshot).
@MainActor
final class IconBitmapCache {
    static let defaultCapacity = 512

    private struct Key: Hashable {
        let name: String
        let pixels: Int
        let appearance: String
    }

    private final class Node {
        let key: Key
        var image: NSImage
        weak var prev: Node?
        var next: Node?

        init(key: Key, image: NSImage) {
            self.key = key
            self.image = image
        }
    }

    let capacity: Int
    private var nodesByKey: [Key: Node] = [:]
    private var head: Node? // MRU
    private var tail: Node? // LRU
    /// Rendered pixel sizes per icon, for the stand-in lookup while rendering is paused.
    private var renderedSizes: [String: [Int]] = [:]
    /// Total LRU evictions since init (diagnostic metric for observing capacity headroom).
    private(set) var evictionCount: Int = 0

    var count: Int { nodesByKey.count }

    init(capacity: Int = IconBitmapCache.defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    func hasCached(name: String, points: CGFloat, displayScale: CGFloat, appearance: NSAppearance?) -> Bool {
        let appearanceName = appearance?.name.rawValue ?? ""
        let pixels = IconRenditionChoice.pixels(points: points, displayScale: displayScale)
        return nodesByKey[Key(name: name, pixels: pixels, appearance: appearanceName)] != nil
    }

    func removeAll(name: String) {
        let keys = nodesByKey.keys.filter { $0.name == name }
        for key in keys {
            if let node = nodesByKey.removeValue(forKey: key) {
                unlink(node)
            }
            renderedSizes.removeValue(forKey: sizesKey(for: key))
        }
    }

    /// Pre-renders any missing scales for one icon using a single source load inside one
    /// `autoreleasepool`, releasing the multi-representation source image immediately.
    func warm(name: String, points: CGFloat, displayScales: [CGFloat], appearance: NSAppearance?,
              source: () -> NSImage) {
        let appearanceName = appearance?.name.rawValue ?? ""
        var missing: [(scale: CGFloat, key: Key)] = []
        var seenPixels = Set<Int>()
        for scale in displayScales where scale.isFinite && scale > 0 {
            let pixels = IconRenditionChoice.pixels(points: points, displayScale: scale)
            let key = Key(name: name, pixels: pixels, appearance: appearanceName)
            guard nodesByKey[key] == nil, seenPixels.insert(pixels).inserted else { continue }
            missing.append((scale: scale, key: key))
        }
        guard !missing.isEmpty else { return }
        autoreleasepool {
            let original = source()
            for item in missing {
                guard let rendered = IconBitmapRenderer.render(
                    original, points: points, displayScale: item.scale, appearance: appearance
                ) else { continue }
                insertOrUpdate(key: item.key, image: rendered)
            }
        }
    }

    /// `allowsRendering == false` (a height drag in progress, where every tick is a new size)
    /// returns the nearest size already rendered and lets the layer scale it; the first request
    /// for an icon still renders, so nothing is ever drawn from the unrendered source.
    func image(name: String, points: CGFloat, displayScale: CGFloat, appearance: NSAppearance?,
               allowsRendering: Bool, source: () -> NSImage) -> NSImage {
        let appearanceName = appearance?.name.rawValue ?? ""
        let pixels = IconRenditionChoice.pixels(points: points, displayScale: displayScale)
        let key = Key(name: name, pixels: pixels, appearance: appearanceName)
        if let node = nodesByKey[key] {
            moveToHead(node)
            return node.image
        }
        let sKey = sizesKey(for: key)
        if !allowsRendering,
           let standIn = IconRenditionChoice.standInPixels(rendered: renderedSizes[sKey] ?? [], target: pixels),
           let standInNode = nodesByKey[Key(name: name, pixels: standIn, appearance: appearanceName)] {
            moveToHead(standInNode)
            return standInNode.image
        }
        return autoreleasepool {
            let original = source()
            guard let rendered = IconBitmapRenderer.render(
                original, points: points, displayScale: displayScale, appearance: appearance
            ) else {
                return original
            }
            insertOrUpdate(key: key, image: rendered)
            return rendered
        }
    }

    private func sizesKey(for key: Key) -> String {
        key.name + "|" + key.appearance
    }

    private func insertOrUpdate(key: Key, image: NSImage) {
        if let existing = nodesByKey[key] {
            existing.image = image
            moveToHead(existing)
            return
        }
        let node = Node(key: key, image: image)
        nodesByKey[key] = node
        prepend(node)
        let sKey = sizesKey(for: key)
        var sizes = renderedSizes[sKey] ?? []
        if !sizes.contains(key.pixels) {
            sizes.append(key.pixels)
            renderedSizes[sKey] = sizes
        }
        while nodesByKey.count > capacity {
            evictLeastRecentlyUsed()
        }
    }

    private func evictLeastRecentlyUsed() {
        guard let victim = tail else { return }
        unlink(victim)
        nodesByKey.removeValue(forKey: victim.key)
        evictionCount += 1
        let sKey = sizesKey(for: victim.key)
        if var sizes = renderedSizes[sKey] {
            sizes.removeAll { $0 == victim.key.pixels }
            if sizes.isEmpty {
                renderedSizes.removeValue(forKey: sKey)
            } else {
                renderedSizes[sKey] = sizes
            }
        }
    }

    private func prepend(_ node: Node) {
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
        if tail == nil { tail = node }
    }

    private func moveToHead(_ node: Node) {
        guard head !== node else { return }
        unlink(node)
        prepend(node)
    }

    private func unlink(_ node: Node) {
        let prev = node.prev
        let next = node.next
        if let prev { prev.next = next } else { head = next }
        if let next { next.prev = prev } else { tail = prev }
        node.prev = nil
        node.next = nil
    }
}

/// Tracks lightweight `(path, stamp)` metadata alongside `IconBitmapCache` so an app moving,
/// updating, or transitioning from a generic placeholder to a real app bundle evicts stale
/// bitmaps of *other* sizes before storing the new metadata.
@MainActor
final class AppIconBitmapStore {
    struct Metadata: Equatable {
        let path: String?
        let stamp: AppIconStamp?
    }

    let bitmaps: IconBitmapCache
    private(set) var metadata: [String: Metadata] = [:]
    private var lastKnownPaths: [String: String] = [:]
    private let resolvePath: (String) -> String?
    private let fileExists: (String) -> Bool
    private let stampAtPath: (String) -> AppIconStamp?
    private let loadFileIcon: (String) -> NSImage
    private let loadGenericIcon: () -> NSImage
    private let onStaleBitmapsInvalidated: () -> Void

    init(
        bitmaps: IconBitmapCache? = nil,
        resolvePath: @escaping (String) -> String?,
        fileExists: @escaping (String) -> Bool,
        stampAtPath: @escaping (String) -> AppIconStamp?,
        loadFileIcon: @escaping (String) -> NSImage,
        loadGenericIcon: @escaping () -> NSImage,
        onStaleBitmapsInvalidated: @escaping () -> Void
    ) {
        self.bitmaps = bitmaps ?? IconBitmapCache()
        self.resolvePath = resolvePath
        self.fileExists = fileExists
        self.stampAtPath = stampAtPath
        self.loadFileIcon = loadFileIcon
        self.loadGenericIcon = loadGenericIcon
        self.onStaleBitmapsInvalidated = onStaleBitmapsInvalidated
    }

    func freshnessSnapshot() -> [AppIconFreshnessChecker.Entry] {
        metadata.compactMap { bundleID, entry in
            guard let path = entry.path else { return nil }
            return AppIconFreshnessChecker.Entry(key: bundleID, path: path, stamp: entry.stamp)
        }
    }

    func applyFreshnessCheck(_ entries: [AppIconFreshnessChecker.Entry]) -> [String] {
        var invalidatedKeys: [String] = []
        for entry in entries {
            // A cache miss may have replaced this entry while the filesystem check ran.
            guard let current = metadata[entry.key], current.path == entry.path,
                  current.stamp != entry.stamp else { continue }
            metadata.removeValue(forKey: entry.key)
            bitmaps.removeAll(name: entry.key)
            invalidatedKeys.append(entry.key)
        }
        return invalidatedKeys
    }

    func image(
        for bundleIdentifier: String,
        points: CGFloat,
        displayScale: CGFloat,
        appearance: NSAppearance?,
        allowsRendering: Bool
    ) -> NSImage {
        bitmaps.image(
            name: bundleIdentifier,
            points: points,
            displayScale: displayScale,
            appearance: appearance,
            allowsRendering: allowsRendering
        ) { loadSourceIcon(for: bundleIdentifier) }
    }

    func warm(
        for bundleIdentifier: String,
        points: CGFloat,
        displayScales: [CGFloat],
        appearance: NSAppearance?
    ) {
        bitmaps.warm(
            name: bundleIdentifier,
            points: points,
            displayScales: displayScales,
            appearance: appearance
        ) { loadSourceIcon(for: bundleIdentifier) }
    }

    func loadSourceIcon(for bundleIdentifier: String) -> NSImage {
        let shared: NSImage
        let path: String?
        let stamp: AppIconStamp?

        if let existing = metadata[bundleIdentifier],
           let existingPath = existing.path,
           fileExists(existingPath) {
            // Fast path on multi-size misses: avoid a LaunchServices lookup while still catching
            // in-place bundle updates via a single stat.
            let currentStamp = stampAtPath(existingPath)
            path = existingPath
            stamp = currentStamp
            if existing.stamp != currentStamp {
                bitmaps.removeAll(name: bundleIdentifier)
                metadata[bundleIdentifier] = Metadata(path: path, stamp: stamp)
                onStaleBitmapsInvalidated()
            }
            shared = loadFileIcon(existingPath)
        } else {
            if let resolvedPath = resolvePath(bundleIdentifier) {
                if lastKnownPaths[bundleIdentifier] == nil, lastKnownPaths.count >= 512 {
                    lastKnownPaths.removeAll()
                }
                lastKnownPaths[bundleIdentifier] = resolvedPath
                path = resolvedPath
                stamp = stampAtPath(resolvedPath)
                shared = loadFileIcon(resolvedPath)
            } else if let lastPath = lastKnownPaths[bundleIdentifier], fileExists(lastPath) {
                // LaunchServices may briefly miss a just-modified bundle; without this fallback,
                // a pathless generic icon would never be checked again.
                path = lastPath
                stamp = stampAtPath(lastPath)
                shared = loadFileIcon(lastPath)
            } else {
                path = nil
                stamp = nil
                shared = loadGenericIcon()
            }

            if let old = metadata[bundleIdentifier], old.path != path || old.stamp != stamp {
                bitmaps.removeAll(name: bundleIdentifier)
                onStaleBitmapsInvalidated()
            }
            if metadata[bundleIdentifier] == nil, metadata.count >= 512 {
                metadata.removeAll()
            }
            metadata[bundleIdentifier] = Metadata(path: path, stamp: stamp)
        }

        // copy() first: `icon(forFile:)` hands out a shared cached NSImage.
        let icon = (shared.copy() as? NSImage) ?? shared
        Self.removePlatedRepresentations(from: icon)
        icon.size = NSSize(width: 32, height: 32)
        return icon
    }

    /// Drops the small @1x representations (16 / 18 / 24 / 32pt at 1x) that IconServices draws on
    /// a grey rounded plate; the @2x and ≥128pt ones cover the same pixel sizes cleanly.
    private static func removePlatedRepresentations(from icon: NSImage) {
        let plated = icon.representations.filter {
            $0.size.width < 128 && CGFloat($0.pixelsWide) <= $0.size.width
        }
        guard plated.count < icon.representations.count else { return }
        plated.forEach(icon.removeRepresentation)
    }
}
