import CoreGraphics
import Foundation

struct WindowLiftCGCandidate: Equatable {
    let key: WindowLiftAvoidance.WindowKey
    let quartzFrame: CGRect
}

struct WindowLiftCGScanResult {
    /// Candidates keyed by the index of their screen context.
    let candidatesByScreenIndex: [Int: WindowLiftCGCandidate]
    let onScreenFrames: [WindowLiftAvoidance.WindowKey: CGRect]
    let liveWindowKeys: Set<WindowLiftAvoidance.WindowKey>?
}

enum WindowLiftCGWindowProbe {
    typealias Query = (CGWindowListOption, CGWindowID) -> CFArray?

    static func frontmostLargeWindow(
        on screenCGFrame: CGRect,
        excludingPID selfPID: pid_t,
        query: Query = CGWindowListCopyWindowInfo
    ) -> WindowLiftCGCandidate? {
        guard let list = CGWindowList(query(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        )) else {
            return nil
        }
        return frontmostLargeWindow(in: list, on: screenCGFrame, excludingPID: selfPID)
    }

    static func capture(
        on contexts: [WindowLiftAvoidanceContext],
        excludingPID selfPID: pid_t,
        includeLiveWindowKeys: Bool,
        includesTiles: Bool,
        trackedKeys: Set<WindowLiftAvoidance.WindowKey>,
        skippedOverlays: [WindowLiftAvoidance.WindowKey: CGRect] = [:],
        query: Query = CGWindowListCopyWindowInfo
    ) -> WindowLiftCGScanResult {
        let onScreenList = CGWindowList(query(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ))

        var onScreenFrames: [WindowLiftAvoidance.WindowKey: CGRect] = [:]
        if let onScreenList {
            for row in onScreenList {
                guard let key = windowKey(in: row),
                      let bounds = row.bounds else { continue }
                onScreenFrames[key] = bounds
            }
        }

        let liveWindowKeys = includeLiveWindowKeys ? Self.liveWindowKeys(query: query) : nil

        // One CG list, filtered once per screen. The lift scan has its own gate
        // (`WindowLiftAvoidance.isLiftCandidate`); `frontmostLargeWindow` below stays the
        // fullscreen probe's 0.7-only filter.
        var candidates: [Int: WindowLiftCGCandidate] = [:]
        if let onScreenList {
            for (index, context) in contexts.enumerated() {
                candidates[index] = frontmostLiftCandidate(
                    in: onScreenList,
                    context: context,
                    excludingPID: selfPID,
                    includesTiles: includesTiles,
                    trackedKeys: trackedKeys,
                    skippedOverlays: skippedOverlays
                )
            }
        }
        return WindowLiftCGScanResult(
            candidatesByScreenIndex: candidates,
            onScreenFrames: onScreenFrames,
            liveWindowKeys: liveWindowKeys
        )
    }

    static func liveWindowKeys(query: Query = CGWindowListCopyWindowInfo) -> Set<WindowLiftAvoidance.WindowKey>? {
        guard let list = CGWindowList(query(
            [.optionAll, .excludeDesktopElements],
            kCGNullWindowID
        )) else {
            return nil
        }
        var keys: Set<WindowLiftAvoidance.WindowKey> = []
        for row in list {
            if let key = windowKey(in: row) { keys.insert(key) }
        }
        return keys
    }

    static func frames(
        for keys: Set<WindowLiftAvoidance.WindowKey>,
        query: Query = CGWindowListCopyWindowInfo
    ) -> [WindowLiftAvoidance.WindowKey: CGRect] {
        guard !keys.isEmpty else { return [:] }

        var frames: [WindowLiftAvoidance.WindowKey: CGRect] = [:]
        for key in keys {
            guard let list = CGWindowList(query(
                [.optionOnScreenAboveWindow, .optionIncludingWindow, .excludeDesktopElements],
                key.cgWindowID
            )),
                  let row = list.first(where: { windowKey(in: $0) == key }),
                  let bounds = row.bounds else {
                continue
            }
            frames[key] = bounds
        }
        return frames
    }

    static func frame(for key: WindowLiftAvoidance.WindowKey) -> CGRect? {
        frames(for: [key])[key]
    }

    private static func frontmostLargeWindow(
        in list: CGWindowList,
        on screenCGFrame: CGRect,
        excludingPID selfPID: pid_t
    ) -> WindowLiftCGCandidate? {
        for row in list {
            guard row.number(for: kCGWindowLayer)?.intValue == 0,
                  let key = windowKey(in: row),
                  key.pid != selfPID,
                  let bounds = row.bounds,
                  bounds.intersects(screenCGFrame),
                  bounds.width > screenCGFrame.width * 0.7,
                  bounds.width >= 80,
                  bounds.height >= 40,
                  (row.number(for: kCGWindowAlpha)?.doubleValue ?? 1) > 0 else {
                continue
            }
            return WindowLiftCGCandidate(key: key, quartzFrame: bounds)
        }
        return nil
    }

    /// Still one candidate per screen. A confirmed overlay (`skippedOverlays`, at the frame it was
    /// confirmed at) is looked through to the *same app's* next candidate only — another app's
    /// candidate behind it ends the walk with none, so an overlay never exposes a covered window
    /// of a different app.
    private static func frontmostLiftCandidate(
        in list: CGWindowList,
        context: WindowLiftAvoidanceContext,
        excludingPID selfPID: pid_t,
        includesTiles: Bool,
        trackedKeys: Set<WindowLiftAvoidance.WindowKey>,
        skippedOverlays: [WindowLiftAvoidance.WindowKey: CGRect]
    ) -> WindowLiftCGCandidate? {
        var overlayPID: pid_t?
        for row in list {
            guard row.number(for: kCGWindowLayer)?.intValue == 0,
                  let key = windowKey(in: row),
                  key.pid != selfPID,
                  let bounds = row.bounds,
                  bounds.intersects(context.screenCGFrame),
                  bounds.width >= 80,
                  bounds.height >= 40,
                  (row.number(for: kCGWindowAlpha)?.doubleValue ?? 1) > 0,
                  WindowLiftAvoidance.isLiftCandidate(
                      quartzFrame: bounds,
                      isTracked: trackedKeys.contains(key),
                      context: context,
                      includesTiles: includesTiles
                  ) else {
                continue
            }
            if let overlayPID, key.pid != overlayPID { return nil }
            if let overlayFrame = skippedOverlays[key],
               WindowLiftAvoidance.framesMatch(bounds, overlayFrame) {
                overlayPID = key.pid
                continue
            }
            return WindowLiftCGCandidate(key: key, quartzFrame: bounds)
        }
        return nil
    }

    private static func windowKey(in row: CGWindowList.Row) -> WindowLiftAvoidance.WindowKey? {
        guard let pid = row.number(for: kCGWindowOwnerPID)?.int32Value,
              let windowID = row.number(for: kCGWindowNumber)?.uint32Value,
              windowID != 0 else {
            return nil
        }
        return WindowLiftAvoidance.WindowKey(pid: pid, cgWindowID: windowID)
    }
}
