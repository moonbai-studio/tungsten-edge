import AppKit
import CoreGraphics
import Foundation

/// Pure state, projection, interaction, geometry and bar-width helpers for the taskbar chip
/// representing Tungsten Edge's own Settings window.
///
/// The Settings window stays out of `AppTracker` / `DockSnapshot` so shared snapshot consumers
/// (window lists, drawer, messaging admission, launch gates) never see it. `StripRefreshHub`
/// injects a synthetic `StripItem` built here with `bundleIdentifier == nil`, isolating it from
/// kept-app, drawer and persisted-order stores.
enum SelfSettingsWindow {
    static let chipID = "self-settings"
    static let windowID = "self-settings"
    static let orderAppKey = "self-settings"

    enum Status: String, Equatable {
        case active
        case inactive
        case minimized

        var windowStatus: WindowStatus {
            switch self {
            case .active: return .active
            case .inactive: return .inactive
            case .minimized: return .minimized
            }
        }
    }

    /// Deliberately carries no CG geometry fields (macOS 12 compatibility; geometry lives outside
    /// Equatable state).
    struct State: Equatable {
        let status: Status
        let displayUUID: String?
        let canMinimize: Bool
    }

    struct LayoutSignal: Equatable {
        let isOpen: Bool
        let displayUUID: String?

        static let closed = LayoutSignal(isOpen: false, displayUUID: nil)

        static func from(_ state: State?) -> LayoutSignal {
            guard let state else { return .closed }
            return LayoutSignal(isOpen: true, displayUUID: state.displayUUID)
        }
    }

    struct BarTopology: Equatable {
        let connectedUUIDs: Set<String>
        let activeUUIDs: Set<String>
        let fallbackUUID: String?
    }

    enum TapAction: Equatable {
        case minimize
        case activate
    }

    static func isSettingsWindow(_ item: StripItem) -> Bool {
        item.id == chipID
    }

    static func isSettingsWindow(id: String) -> Bool {
        id == chipID
    }

    static func tapAction(for state: State) -> TapAction {
        state.status == .active && state.canMinimize ? .minimize : .activate
    }

    static func displayTitle(appName: String) -> String {
        String(format: String(localized: "%@ — Settings"), appName)
    }

    static func makeStripItem(
        state: State,
        appName: String,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier
    ) -> StripItem {
        StripItem(
            id: chipID,
            title: displayTitle(appName: appName),
            status: state.status.windowStatus.rawValue,
            appID: orderAppKey,
            bundleIdentifier: nil,
            sameAppCardCount: 1,
            showsTitle: false,
            isAppLevelFallback: false,
            canMinimize: state.canMinimize,
            canHide: false,
            canClose: true,
            isOnDesktop: state.status != .minimized,
            cgWindowID: nil,
            bounds: nil,
            pid: pid,
            displayUUID: state.displayUUID,
            actionWindowID: windowID,
            memberWindowIDs: [windowID]
        )
    }

    /// Appends the Settings window chip to taskbar strip items without mutating `DockSnapshot`.
    /// When the Settings window is active, other chips with `"active"` status are downgraded to
    /// `"inactive"` in this projection so the front-window bar never double-highlights.
    static func projectStripItems(
        _ baseItems: [StripItem],
        selfSettings: State?,
        appName: String,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier
    ) -> [StripItem] {
        guard let selfSettings else { return baseItems }
        var result: [StripItem]
        if selfSettings.status == .active {
            result = baseItems.map { item in
                item.status == WindowStatus.active.rawValue
                    ? item.withStatus(WindowStatus.inactive.rawValue)
                    : item
            }
        } else {
            result = baseItems
        }
        result.append(makeStripItem(state: selfSettings, appName: appName, pid: pid))
        return result
    }

    /// Clears external optimistic `.active` predictions created at or before the moment the
    /// Settings window took focus, so stale predictions cannot steal the front-window bar.
    static func pruningStaleActivePredictions(
        _ optimisticStates: [String: OptimisticWindowState],
        activatedAt: Date
    ) -> [String: OptimisticWindowState] {
        optimisticStates.filter { _, state in
            !(state.status == .active && state.createdAt <= activatedAt)
        }
    }

    /// Late handoff-active predictions from external actions dispatched at or before the latest
    /// Settings window activation are discarded rather than overwriting current focus.
    static func shouldDiscardHandoffPrediction(
        dispatchedAt: Date,
        lastSelfSettingsActivatedAt: Date?
    ) -> Bool {
        guard let lastSelfSettingsActivatedAt else { return false }
        return dispatchedAt <= lastSelfSettingsActivatedAt
    }

    /// Whether a taskbar unit renders the Settings chip under the given placement and display
    /// topology. Reuses `StripDisplayFilter` so width subscriptions match strip projection.
    static func isRenderedOnBar(
        signal: LayoutSignal,
        placement: TaskbarScreenPlacement,
        displayUUID: String?,
        topology: BarTopology
    ) -> Bool {
        guard signal.isOpen else { return false }
        guard placement == .allScreensPerDisplay, let displayUUID else { return true }
        let effectiveActive = topology.activeUUIDs.isEmpty ? topology.connectedUUIDs : topology.activeUUIDs
        let filter = StripDisplayFilter(
            scope: displayUUID,
            connectedUUIDs: topology.connectedUUIDs,
            activeUUIDs: effectiveActive,
            primaryUUID: topology.fallbackUUID
        )
        return filter.shows(.window(displayUUID: signal.displayUUID))
    }

    /// Re-anchors `labelFollowRestWidth` when a card is added or removed mid-label-animation so
    /// subsequent label-follow ticks advance from the new card-count width instead of snapping
    /// back to the pre-change total width.
    static func reanchoredLabelFollowRestWidth(
        measuredWidth: CGFloat,
        labelBoxStart: [String: CGFloat],
        labelBoxLive: [String: CGFloat]
    ) -> CGFloat {
        let currentDelta = labelBoxStart.reduce(CGFloat(0)) { acc, entry in
            acc + ((labelBoxLive[entry.key] ?? entry.value) - entry.value)
        }
        return measuredWidth - currentDelta
    }

    /// Computes the target AppKit window frame when moving the Settings window onto another
    /// display, converting AppKit -> Quartz -> `WindowDisplayMove.targetFrame` -> AppKit and
    /// applying `AccessoryWindowPresentation.repairedFrame` clamping when needed.
    static func movedAppKitFrame(
        windowAppKitFrame: CGRect,
        sourceDisplayUUID: String?,
        targetDisplayUUID: String,
        targetVisibleAppKitFrame: CGRect,
        titlebarHeight: CGFloat,
        table: WindowDisplayAttribution.Table,
        primaryScreenHeight: CGFloat
    ) -> CGRect? {
        guard let target = table.displays.first(where: { $0.uuid == targetDisplayUUID }),
              isValidRect(windowAppKitFrame),
              isValidRect(targetVisibleAppKitFrame),
              primaryScreenHeight.isFinite else {
            return nil
        }
        let source = sourceDisplayUUID.flatMap { uuid in
            table.displays.first { $0.uuid == uuid }
        }
        let quartzWindow = WindowLiftAvoidance.quartzFrame(
            fromAppKit: windowAppKitFrame,
            primaryScreenHeight: primaryScreenHeight
        )
        let movedQuartz = WindowDisplayMove.targetFrame(
            window: quartzWindow,
            from: source,
            to: target
        )
        let convertedAppKitFrame = WindowLiftAvoidance.appKitFrame(
            fromQuartz: movedQuartz,
            primaryScreenHeight: primaryScreenHeight
        )
        return AccessoryWindowPresentation.repairedFrame(
            windowFrame: convertedAppKitFrame,
            titlebarHeight: titlebarHeight,
            visibleFrames: [targetVisibleAppKitFrame],
            preferredVisibleFrame: targetVisibleAppKitFrame,
            isFirstPresentation: false
        ) ?? convertedAppKitFrame
    }

    /// Dismisses every sheet attached to a reused window before closing or tearing down content
    /// so AppKit sheets (such as `NSAlert.beginSheetModal`) never linger into a later `present()`.
    @MainActor
    static func dismissAttachedSheets(on window: NSWindow) {
        for sheet in window.sheets.reversed() {
            window.endSheet(sheet, returnCode: .cancel)
            sheet.orderOut(nil)
        }
        if let sheet = window.attachedSheet {
            window.endSheet(sheet, returnCode: .cancel)
            sheet.orderOut(nil)
        }
    }

    static func shouldApplyRemoveIconConfirmation(
        response: NSApplication.ModalResponse,
        capturedGeneration: UInt64,
        currentGeneration: UInt64,
        hostMatches: Bool,
        iconPickerIdle: Bool
    ) -> Bool {
        response == .alertSecondButtonReturn
            && capturedGeneration == currentGeneration
            && hostMatches
            && iconPickerIdle
    }

    /// Drops a pending cross-display target as soon as the updated display topology no longer
    /// contains it, so a later replug cannot revive a stale target.
    static func reconciledPendingDisplayUUID(
        _ pendingDisplayUUID: String?,
        in table: WindowDisplayAttribution.Table
    ) -> String? {
        guard let pendingDisplayUUID,
              table.displays.contains(where: { $0.uuid == pendingDisplayUUID }) else {
            return nil
        }
        return pendingDisplayUUID
    }

    // MARK: - Custom Minimize & Restore

    /// Live taskbar candidate evaluated when choosing where the Settings window flies on minimize
    /// and emerges from on restore. Kept free of `Hashable`/`Codable` for macOS 12 compatibility.
    struct MinimizeBarCandidate: Equatable {
        let displayUUID: String?
        let screenFrame: CGRect
        let rendersSettingsChip: Bool
        let isBarVisible: Bool
        let chipScreenRect: CGRect?
        let barTargetRect: CGRect?
    }

    enum MinimizeDestination: Equatable {
        /// Visible taskbar chip (or bar-level fallback when the chip rect has not reported yet).
        case chip(rect: CGRect, screenFrame: CGRect)
        /// Taskbar on the Settings window's screen is currently hidden (edge auto-hide / fullscreen):
        /// aim at the matching horizontal position on that screen's bottom edge.
        case hiddenBarEdge(rect: CGRect, screenFrame: CGRect)
        /// No usable visible/same-screen taskbar target (or Reduce Motion is enabled).
        case fadeInPlace
    }

    struct MinimizePose: Equatable {
        let center: CGPoint
        let scale: CGFloat
        let opacity: CGFloat
    }

    struct MinimizeCubicBezier: Equatable {
        let c1x: CGFloat
        let c1y: CGFloat
        let c2x: CGFloat
        let c2y: CGFloat

        static let minimize = MinimizeCubicBezier(c1x: 0.36, c1y: 0.0, c2x: 0.22, c2y: 1.0)
        static let restore = MinimizeCubicBezier(c1x: 0.18, c1y: 0.88, c2x: 0.28, c2y: 1.0)
        static let fade = MinimizeCubicBezier(c1x: 0.25, c1y: 0.1, c2x: 0.25, c2y: 1.0)

        /// Evaluates y(t) for a standard CSS/Core Animation cubic-bezier with endpoints (0,0)-(1,1).
        func evaluate(_ input: CGFloat) -> CGFloat {
            let x = min(max(input, 0), 1)
            if x <= 0 { return 0 }
            if x >= 1 { return 1 }

            // Solve B_x(u) = x via Newton-Raphson with bisection fallback.
            var u = x
            for _ in 0..<6 {
                let err = sampleX(u) - x
                if abs(err) < 1e-6 { break }
                let d = sampleDerivativeX(u)
                if abs(d) < 1e-6 { break }
                u = min(max(u - err / d, 0), 1)
            }
            if abs(sampleX(u) - x) >= 1e-5 {
                var lo: CGFloat = 0
                var hi: CGFloat = 1
                u = x
                for _ in 0..<14 {
                    let mid = (lo + hi) * 0.5
                    if sampleX(mid) < x {
                        lo = mid
                    } else {
                        hi = mid
                    }
                    u = mid
                }
            }
            return sampleY(u)
        }

        private func sampleX(_ u: CGFloat) -> CGFloat {
            let inv = 1 - u
            return 3 * inv * inv * u * c1x + 3 * inv * u * u * c2x + u * u * u
        }

        private func sampleY(_ u: CGFloat) -> CGFloat {
            let inv = 1 - u
            return 3 * inv * inv * u * c1y + 3 * inv * u * u * c2y + u * u * u
        }

        private func sampleDerivativeX(_ u: CGFloat) -> CGFloat {
            let inv = 1 - u
            return 3 * inv * inv * c1x + 6 * inv * u * (c2x - c1x) + 3 * u * u * (1 - c2x)
        }
    }

    struct MinimizeOpacityKeyframes: Equatable {
        let values: [CGFloat]
        let keyTimes: [CGFloat]

        func evaluate(_ input: CGFloat) -> CGFloat {
            guard !values.isEmpty, values.count == keyTimes.count else { return 1 }
            let t = min(max(input, 0), 1)
            if t <= keyTimes[0] { return values[0] }
            for idx in 1..<keyTimes.count {
                let t1 = keyTimes[idx]
                if t <= t1 {
                    let t0 = keyTimes[idx - 1]
                    let span = t1 - t0
                    guard span > 1e-6 else { return values[idx] }
                    let frac = (t - t0) / span
                    return values[idx - 1] + (values[idx] - values[idx - 1]) * frac
                }
            }
            return values[values.count - 1]
        }
    }

    struct MinimizeFlight: Equatable {
        enum Direction: Equatable {
            case minimize
            case restore
        }

        static let baseDuration: TimeInterval = 0.26
        static let fadeDuration: TimeInterval = 0.18
        static let reduceMotionDuration: TimeInterval = 0.14
        static let minInterruptedFraction: Double = 0.28

        let direction: Direction
        let startPose: MinimizePose
        let endPose: MinimizePose
        let duration: TimeInterval
        let curve: MinimizeCubicBezier
        let opacityKeyframes: MinimizeOpacityKeyframes

        func pose(atElapsed elapsed: TimeInterval) -> MinimizePose {
            guard duration > 0 else { return endPose }
            let progress = CGFloat(min(max(elapsed / duration, 0), 1))
            let eased = curve.evaluate(progress)
            let center = CGPoint(
                x: startPose.center.x + (endPose.center.x - startPose.center.x) * eased,
                y: startPose.center.y + (endPose.center.y - startPose.center.y) * eased
            )
            let scale = startPose.scale + (endPose.scale - startPose.scale) * eased
            let opacity = opacityKeyframes.evaluate(progress)
            return MinimizePose(center: center, scale: scale, opacity: opacity)
        }

        static func forMinimize(
            windowFrame: CGRect,
            destination: MinimizeDestination,
            interruptedPose: MinimizePose? = nil,
            reduceMotion: Bool = false
        ) -> MinimizeFlight {
            let windowCenter = CGPoint(x: windowFrame.midX, y: windowFrame.midY)
            let start = interruptedPose ?? MinimizePose(center: windowCenter, scale: 1, opacity: 1)

            switch destination {
            case let .chip(rect, _), let .hiddenBarEdge(rect, _):
                let targetScale = uniformScale(from: windowFrame, to: rect)
                let end = MinimizePose(
                    center: CGPoint(x: rect.midX, y: rect.midY),
                    scale: targetScale,
                    opacity: 0
                )
                let duration: TimeInterval
                if interruptedPose != nil {
                    let span = max(0.01, abs(1 - targetScale))
                    let remaining = Double(abs(start.scale - targetScale) / span)
                    duration = baseDuration * min(max(remaining, minInterruptedFraction), 1)
                } else {
                    duration = baseDuration
                }
                let opacityKeyframes: MinimizeOpacityKeyframes = start.opacity >= 0.99
                    ? MinimizeOpacityKeyframes(values: [1, 1, 0], keyTimes: [0, 0.55, 1])
                    : MinimizeOpacityKeyframes(values: [start.opacity, 0], keyTimes: [0, 1])
                return MinimizeFlight(
                    direction: .minimize,
                    startPose: start,
                    endPose: end,
                    duration: duration,
                    curve: .minimize,
                    opacityKeyframes: opacityKeyframes
                )

            case .fadeInPlace:
                let endScale: CGFloat = reduceMotion ? 1.0 : 0.92
                let end = MinimizePose(center: windowCenter, scale: endScale, opacity: 0)
                let base = reduceMotion ? reduceMotionDuration : fadeDuration
                let duration = interruptedPose != nil
                    ? base * min(max(Double(start.opacity), minInterruptedFraction), 1)
                    : base
                return MinimizeFlight(
                    direction: .minimize,
                    startPose: start,
                    endPose: end,
                    duration: duration,
                    curve: .fade,
                    opacityKeyframes: MinimizeOpacityKeyframes(values: [start.opacity, 0], keyTimes: [0, 1])
                )
            }
        }

        static func forRestore(
            windowFrame: CGRect,
            origin: MinimizeDestination,
            interruptedPose: MinimizePose? = nil,
            reduceMotion: Bool = false
        ) -> MinimizeFlight {
            let windowCenter = CGPoint(x: windowFrame.midX, y: windowFrame.midY)
            let end = MinimizePose(center: windowCenter, scale: 1, opacity: 1)

            if let interrupted = interruptedPose {
                let referenceScale: CGFloat
                switch origin {
                case let .chip(rect, _), let .hiddenBarEdge(rect, _):
                    referenceScale = uniformScale(from: windowFrame, to: rect)
                case .fadeInPlace:
                    referenceScale = reduceMotion ? 0.92 : 0.92
                }
                let base = origin == .fadeInPlace
                    ? (reduceMotion ? reduceMotionDuration : fadeDuration)
                    : baseDuration
                let span = max(0.01, abs(1 - referenceScale))
                let scaleRemaining = Double(abs(1 - interrupted.scale) / span)
                let opacityRemaining = Double(abs(1 - interrupted.opacity))
                let remaining = max(scaleRemaining, opacityRemaining)
                let duration = base * min(max(remaining, minInterruptedFraction), 1)
                let opacityKeyframes: MinimizeOpacityKeyframes = origin == .fadeInPlace
                    ? MinimizeOpacityKeyframes(values: [interrupted.opacity, 1], keyTimes: [0, 1])
                    : MinimizeOpacityKeyframes(values: [interrupted.opacity, 1, 1], keyTimes: [0, 0.35, 1])
                return MinimizeFlight(
                    direction: .restore,
                    startPose: interrupted,
                    endPose: end,
                    duration: duration,
                    curve: origin == .fadeInPlace ? .fade : .restore,
                    opacityKeyframes: opacityKeyframes
                )
            }

            switch origin {
            case let .chip(rect, _), let .hiddenBarEdge(rect, _):
                let originScale = uniformScale(from: windowFrame, to: rect)
                let start = MinimizePose(
                    center: CGPoint(x: rect.midX, y: rect.midY),
                    scale: originScale,
                    opacity: 0
                )
                return MinimizeFlight(
                    direction: .restore,
                    startPose: start,
                    endPose: end,
                    duration: baseDuration,
                    curve: .restore,
                    opacityKeyframes: MinimizeOpacityKeyframes(values: [0, 1, 1], keyTimes: [0, 0.40, 1])
                )

            case .fadeInPlace:
                let startScale: CGFloat = reduceMotion ? 1.0 : 0.92
                let start = MinimizePose(center: windowCenter, scale: startScale, opacity: 0)
                let duration = reduceMotion ? reduceMotionDuration : fadeDuration
                return MinimizeFlight(
                    direction: .restore,
                    startPose: start,
                    endPose: end,
                    duration: duration,
                    curve: .fade,
                    opacityKeyframes: MinimizeOpacityKeyframes(values: [0, 1], keyTimes: [0, 1])
                )
            }
        }

        private static func uniformScale(from windowFrame: CGRect, to targetRect: CGRect) -> CGFloat {
            guard windowFrame.width > 0, windowFrame.height > 0 else { return 0.1 }
            let raw = min(targetRect.width / windowFrame.width, targetRect.height / windowFrame.height)
            return min(max(raw, 0.04), 0.25)
        }
    }

    struct ShadowBleed: Equatable {
        let left: CGFloat
        let right: CGFloat
        let bottom: CGFloat
        let top: CGFloat

        /// At least 3σ clearance for `shadowRadius = 26` + `shadowOffset = (0, -14)` so the
        /// localized corridor panel never clips the drop shadow before handoff to the real window.
        static let standard = ShadowBleed(left: 78, right: 78, bottom: 92, top: 64)
    }

    enum DisplayMovePresentation: Equatable {
        case noChange
        case orderFrontOnly
        case activateAndFocus
    }

    /// Decides how `moveToDisplay` presents the Settings window after updating its frame.
    /// A visible window moves without stealing focus; interrupting an in-flight restore honors
    /// whether the user had stayed active during the restore.
    static func displayMovePresentation(
        wasRestoring: Bool,
        restoreShouldActivate: Bool,
        isWindowVisible: Bool
    ) -> DisplayMovePresentation {
        if wasRestoring {
            return restoreShouldActivate ? .activateAndFocus : .orderFrontOnly
        }
        return isWindowVisible ? .noChange : .orderFrontOnly
    }

    /// Computes the minimal local overlay panel frame on `screenFrame` covering both endpoints of
    /// `flight` plus scale-weighted shadow bleed, clamped to `screenFrame`. Avoids full-screen
    /// transparent panels above other apps (`Docs/05` DingTalk avatar-card quirk) and prevents the
    /// tiny chip-end pose from spilling shadow bleed onto an adjacent display.
    static func overlayPanelFrame(
        snapshotSize: CGSize,
        flight: MinimizeFlight,
        screenFrame: CGRect,
        shadowBleed: ShadowBleed = .standard
    ) -> CGRect? {
        guard snapshotSize.width > 0, snapshotSize.height > 0, isValidRect(screenFrame) else {
            return nil
        }
        let startRect = expandedPoseRect(
            centeredAt: flight.startPose.center,
            size: snapshotSize,
            scale: flight.startPose.scale,
            shadowBleed: shadowBleed
        )
        let endRect = expandedPoseRect(
            centeredAt: flight.endPose.center,
            size: snapshotSize,
            scale: flight.endPose.scale,
            shadowBleed: shadowBleed
        )
        let expanded = startRect.union(endRect)
        let raw = expanded.intersection(screenFrame)
        guard isValidRect(raw) else { return nil }
        let minX = max(screenFrame.minX, floor(raw.minX))
        let minY = max(screenFrame.minY, floor(raw.minY))
        let maxX = min(screenFrame.maxX, ceil(raw.maxX))
        let maxY = min(screenFrame.maxY, ceil(raw.maxY))
        let clipped = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        guard isValidRect(clipped) else { return nil }
        return clipped
    }

    private static func expandedPoseRect(
        centeredAt center: CGPoint,
        size: CGSize,
        scale: CGFloat,
        shadowBleed: ShadowBleed
    ) -> CGRect {
        let w = max(1, size.width * scale)
        let h = max(1, size.height * scale)
        let bleedScale = max(0, scale)
        return CGRect(
            x: center.x - w * 0.5 - shadowBleed.left * bleedScale,
            y: center.y - h * 0.5 - shadowBleed.bottom * bleedScale,
            width: w + (shadowBleed.left + shadowBleed.right) * bleedScale,
            height: h + (shadowBleed.bottom + shadowBleed.top) * bleedScale
        )
    }

    static func resolveMinimizeDestination(
        windowFrame: CGRect,
        windowDisplayUUID: String?,
        candidates: [MinimizeBarCandidate],
        reduceMotion: Bool = false
    ) -> MinimizeDestination {
        guard !reduceMotion, isValidRect(windowFrame) else { return .fadeInPlace }
        let rendering = candidates.filter(\.rendersSettingsChip)
        let owner = rendering.first(where: { $0.displayUUID != nil && $0.displayUUID == windowDisplayUUID })
            ?? rendering.first(where: \.isBarVisible)
            ?? rendering.first
        guard let owner, isValidRect(owner.screenFrame) else { return .fadeInPlace }

        let validChip = owner.chipScreenRect.flatMap { rect -> CGRect? in
            guard isValidRect(rect), owner.screenFrame.intersects(rect) else { return nil }
            return rect
        }
        let validBar = owner.barTargetRect.flatMap { rect -> CGRect? in
            guard isValidRect(rect), owner.screenFrame.intersects(rect) else { return nil }
            return rect
        }

        if owner.isBarVisible {
            if let chip = validChip {
                let resolvedChip = clampChipRect(chip, withinBar: validBar)
                return .chip(rect: resolvedChip, screenFrame: owner.screenFrame)
            }
            if let bar = validBar {
                let side = min(max(bar.height, 28), 48)
                let fallback = CGRect(
                    x: bar.midX - side * 0.5,
                    y: bar.midY - side * 0.5,
                    width: side,
                    height: side
                )
                return .chip(rect: fallback, screenFrame: owner.screenFrame)
            }
            return .fadeInPlace
        }

        // Honor authoritative display attribution when both UUIDs are known so a window merely
        // straddling a screen edge never misclassifies an auto-hidden bar on the neighbor screen
        // as same-screen. Fall back to the window center only when UUIDs are unavailable.
        let sameScreen: Bool
        if let ownerUUID = owner.displayUUID, let windowUUID = windowDisplayUUID {
            sameScreen = ownerUUID == windowUUID
        } else {
            let windowCenter = CGPoint(x: windowFrame.midX, y: windowFrame.midY)
            sameScreen = owner.screenFrame.contains(windowCenter)
        }
        guard sameScreen else { return .fadeInPlace }

        let side = min(max(validChip?.height ?? validBar?.height ?? 36, 28), 52)
        let half = side * 0.5
        let rawX = validChip?.midX ?? validBar?.midX ?? windowFrame.midX
        let clampedX = min(max(rawX, owner.screenFrame.minX + half), owner.screenFrame.maxX - half)
        let edgeRect = CGRect(
            x: clampedX - half,
            y: owner.screenFrame.minY,
            width: side,
            height: side
        )
        return .hiddenBarEdge(rect: edgeRect, screenFrame: owner.screenFrame)
    }

    /// Matches plain `⌘M` (ignoring Caps Lock / NumLock / Function flags, rejecting Shift/Option/Control).
    static func isMinimizeKeyEquivalent(
        charactersIgnoringModifiers: String?,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        let relevant = modifierFlags.intersection([.command, .option, .control, .shift])
        guard relevant == .command else { return false }
        return charactersIgnoringModifiers?.lowercased() == "m"
    }

    private static func clampChipRect(_ chip: CGRect, withinBar bar: CGRect?) -> CGRect {
        guard let bar, bar.width > 0 else { return chip }
        let width = min(chip.width, bar.width)
        let half = width * 0.5
        let clampedMidX = min(max(chip.midX, bar.minX + half), bar.maxX - half)
        return CGRect(x: clampedMidX - half, y: chip.minY, width: width, height: chip.height)
    }

    private static func isValidRect(_ rect: CGRect) -> Bool {
        !rect.isNull
            && !rect.isEmpty
            && rect.minX.isFinite
            && rect.minY.isFinite
            && rect.width.isFinite
            && rect.height.isFinite
            && rect.width > 0
            && rect.height > 0
    }
}
