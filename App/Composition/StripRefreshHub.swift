import Combine
import Foundation

/// What one taskbar observes instead of `AppRuntime`: it publishes only when that bar's
/// `StripRefreshKey` changed. Created by `StripRefreshHub.makeFeed`, one per `DockStripView`.
@MainActor
final class StripRuntimeFeed: ObservableObject {
    let runtime: AppRuntime
    let hub: StripRefreshHub
    /// The bar's screen in per-display mode (`PanelCoordinator.fixedUnitDisplayUUID`); nil = the
    /// single following bar, which draws every screen's windows.
    let displayUUID: String?
    let objectWillChange = ObservableObjectPublisher()
    fileprivate var lastKey: StripRefreshKey?

    fileprivate init(runtime: AppRuntime, hub: StripRefreshHub, displayUUID: String?) {
        self.runtime = runtime
        self.hub = hub
        self.displayUUID = displayUUID
    }
}

/// Shared by every taskbar: builds the strip items once per snapshot for all bars, and after
/// each runtime change (`AppRuntime.stripInputsDidChange`) invalidates only the bars whose
/// inputs changed. A bar it skips also skips its projection and every card diff.
@MainActor
final class StripRefreshHub {
    private struct WeakFeed { weak var feed: StripRuntimeFeed? }
    private struct ItemsMemo {
        let snapshot: DockSnapshot
        let showTrash: Bool
        let selfSettingsState: SelfSettingsWindow.State?
        let trashAbsorbedIDs: Set<WindowID>
        let items: [StripItem]
    }

    private let runtime: AppRuntime
    private let messagingStore: MessagingAppStore
    private let settingsStore: AppSettingsStore
    private let displayTopologyStore: DisplayTopologyStore
    private let dragController: DragController
    private var feeds: [WeakFeed] = []
    private var memo: ItemsMemo?
    private var subscription: AnyCancellable?
    private let scopedRefresh = DebugSwitch.stripRefreshScope.isEnabled(in: ProcessInfo.processInfo.environment)

    init(runtime: AppRuntime,
         messagingStore: MessagingAppStore,
         settingsStore: AppSettingsStore,
         displayTopologyStore: DisplayTopologyStore,
         dragController: DragController) {
        self.runtime = runtime
        self.messagingStore = messagingStore
        self.settingsStore = settingsStore
        self.displayTopologyStore = displayTopologyStore
        self.dragController = dragController
        // Synchronous on purpose: the invalidation must land in the same main-queue turn as the
        // change, before the width subscription's `fittingSize` lays the bar out.
        subscription = runtime.stripInputsDidChange.sink { [weak self] in self?.refresh() }
    }

    func makeFeed(displayUUID: String?) -> StripRuntimeFeed {
        let feed = StripRuntimeFeed(runtime: runtime, hub: self, displayUUID: displayUUID)
        feeds.removeAll { $0.feed == nil }
        feeds.append(WeakFeed(feed: feed))
        return feed
    }

    /// The live snapshot's strip items (Finder's Trash window removed when the Trash chip stands in
    /// for it), built once per snapshot however many bars render it.
    func stripItems(showTrash: Bool) -> (trashAbsorbedIDs: Set<WindowID>, items: [StripItem]) {
        let snapshot = runtime.snapshot
        let selfSettings = runtime.selfSettingsState
        if let memo, memo.showTrash == showTrash,
           memo.selfSettingsState == selfSettings,
           memo.snapshot == snapshot {
            return (memo.trashAbsorbedIDs, memo.items)
        }
        let absorbed = showTrash
            ? TrashWindowAbsorption.absorbedWindowIDs(in: snapshot, trashTitles: TrashWindowLookup.liveTitles) : []
        let stripSnapshot = showTrash ? TrashWindowAbsorption.removing(absorbed, from: snapshot) : snapshot
        let baseItems = StripItem.items(from: stripSnapshot)
        let items = SelfSettingsWindow.projectStripItems(
            baseItems,
            selfSettings: selfSettings,
            appName: AppDelegate.localizedDisplayName,
            pid: ProcessInfo.processInfo.processIdentifier
        )
        memo = ItemsMemo(
            snapshot: snapshot,
            showTrash: showTrash,
            selfSettingsState: selfSettings,
            trashAbsorbedIDs: absorbed,
            items: items
        )
        return (absorbed, items)
    }

    private func refresh() {
        feeds.removeAll { $0.feed == nil }
        guard !feeds.isEmpty else { return }
        guard scopedRefresh else {
            feeds.forEach { $0.feed?.objectWillChange.send() }
            return
        }
        let (absorbed, items) = stripItems(showTrash: settingsStore.showTrash)
        let perDisplay = settingsStore.taskbarScreenPlacement == .allScreensPerDisplay
            // The carried card is drawn on whichever bar claims it, not by its screen.
            && dragController.carriedPayload == nil
        let connected = displayTopologyStore.table.connectedUUIDs
        let messaging = Set(messagingStore.bundleIDs)
        for box in feeds {
            guard let feed = box.feed else { continue }
            let scope: StripRefreshKey.Scope = perDisplay
                ? feed.displayUUID.map { .display(uuid: $0, connectedUUIDs: connected) } ?? .allWindows
                : .allWindows
            let key = StripRefreshKey(
                items: items,
                trashAbsorbedIDs: absorbed,
                scope: scope,
                messagingBundleIDs: messaging,
                heldTitles: runtime.heldLabelTitlesByChipID,
                optimisticStates: runtime.optimisticStatesByWindowID,
                noWindowHomeByBundle: runtime.noWindowHomeByBundle,
                launchingBundleIDs: runtime.launchingBundleIDs
            )
            guard key != feed.lastKey else { continue }
            feed.lastKey = key
            feed.objectWillChange.send()
        }
    }
}
