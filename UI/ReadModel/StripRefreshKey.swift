import Foundation

/// Everything one taskbar's rendering reads from `AppRuntime`, reduced so that changes this bar
/// cannot show leave it equal: a window moving inside its screen, or — in per-display mode — a
/// window on another screen being renamed, focused or minimized. `StripRefreshHub` re-renders a bar
/// only when its key changes, so the key must over-approximate: whatever `makeProjection` or a card
/// reads from the runtime for a card this bar could draw belongs in it.
struct StripRefreshKey: Equatable {
    /// Which cards this bar may leave out of `drawnItems`.
    enum Scope: Equatable {
        /// The bar draws every screen's windows (single bar, mode ③, a drag in flight).
        case allWindows
        /// Mode ④: a plain window attributed to another **connected** screen is never drawn here
        /// (`StripDisplayFilter.shows(.window)`); an unknown or disconnected screen falls back to
        /// the primary bar, so those stay in.
        case display(uuid: String, connectedUUIDs: Set<String>)
    }

    /// Facts read for every card whichever screen it is on: identity and order (shared order
    /// layer, kept placeholders, app keys), screen attribution (the display filter), hidden state
    /// (messaging launchers), and the action window (the front-window prediction lookup).
    struct Placement: Equatable {
        let id: String
        let actionWindowID: String
        let bundleIdentifier: String?
        let appID: String
        let isAppLevelFallback: Bool
        let displayUUID: String?
        let isHidden: Bool
    }

    /// A card this bar may draw, compared by `StripItem.rendersSame` (a move alone stays equal).
    struct Drawn: Equatable {
        let item: StripItem
        static func == (lhs: Drawn, rhs: Drawn) -> Bool { lhs.item.rendersSame(as: rhs.item) }
    }

    let placements: [Placement]
    let drawnItems: [Drawn]
    /// Messaging apps' windows on any screen, frames included: the zone's main window is chosen by
    /// title and area, and the zone is on every bar.
    let messagingItems: [StripItem]
    let trashAbsorbedIDs: Set<WindowID>
    let heldTitles: [String: String]
    let optimisticStates: [String: OptimisticWindowState]
    let noWindowHomeByBundle: [String: String]
    let launchingBundleIDs: Set<String>

    init(
        items: [StripItem],
        trashAbsorbedIDs: Set<WindowID>,
        scope: Scope,
        messagingBundleIDs: Set<String>,
        heldTitles: [String: String],
        optimisticStates: [String: OptimisticWindowState],
        noWindowHomeByBundle: [String: String],
        launchingBundleIDs: Set<String>
    ) {
        var placements: [Placement] = []
        var drawn: [Drawn] = []
        var messaging: [StripItem] = []
        var drawnIDs = Set<String>()
        placements.reserveCapacity(items.count)
        for item in items {
            placements.append(Placement(
                id: item.id, actionWindowID: item.actionWindowID,
                bundleIdentifier: item.bundleIdentifier, appID: item.appID,
                isAppLevelFallback: item.isAppLevelFallback, displayUUID: item.displayUUID,
                isHidden: item.status == WindowStatus.hidden.rawValue))
            if let bid = item.bundleIdentifier, messagingBundleIDs.contains(bid) {
                messaging.append(item)
            } else if !Self.drawnElsewhere(item, scope: scope) {
                drawn.append(Drawn(item: item))
                drawnIDs.insert(item.id)
            }
        }
        self.placements = placements
        self.drawnItems = drawn
        self.messagingItems = messaging
        self.trashAbsorbedIDs = trashAbsorbedIDs
        let messagingIDs = Set(messaging.map(\.id))
        self.heldTitles = heldTitles.filter { drawnIDs.contains($0.key) || messagingIDs.contains($0.key) }
        self.optimisticStates = optimisticStates
        self.noWindowHomeByBundle = noWindowHomeByBundle
        self.launchingBundleIDs = launchingBundleIDs
    }

    private static func drawnElsewhere(_ item: StripItem, scope: Scope) -> Bool {
        guard case let .display(uuid, connectedUUIDs) = scope, !item.isAppLevelFallback,
              let key = item.displayUUID, connectedUUIDs.contains(key) else { return false }
        return key != uuid
    }
}
