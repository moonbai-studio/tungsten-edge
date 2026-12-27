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
