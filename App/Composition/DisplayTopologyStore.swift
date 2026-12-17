import Combine

/// The single source for the connected-display table (display UUID + Quartz frame + primary).
/// The taskbar projection (mode ④'s per-display filter) and the window inventory (`AppTracker`'s
/// attribution key) read this same table, so the two can never disagree about which display a
/// window is on. `TaskbarScreenOrchestrator` is the sole sampler of the screen-parameters
/// notification and pushes one shared snapshot in here; this type never re-reads the screens.
@MainActor
final class DisplayTopologyStore: ObservableObject {
    @Published private(set) var table: WindowDisplayAttribution.Table
    @Published private(set) var activeMultiDisplayUUIDs: Set<String> = []
    @Published private(set) var fallbackMultiDisplayUUID: String?
    private(set) var latestSnapshot: ScreenTopologySnapshot
    private var excludedMultiDisplayUUIDs: Set<String> = []

    init(initialSnapshot snapshot: ScreenTopologySnapshot) {
        latestSnapshot = snapshot
        table = snapshot.attributionTable
        recomputeMultiDisplayRouting()
    }

    func apply(_ snapshot: ScreenTopologySnapshot) {
        latestSnapshot = snapshot
        if snapshot.attributionTable != table {
            table = snapshot.attributionTable
        }
        recomputeMultiDisplayRouting()
    }

    func updateMultiDisplayExclusions(_ excluded: Set<String>) {
        guard excluded != excludedMultiDisplayUUIDs else { return }
        excludedMultiDisplayUUIDs = excluded
        recomputeMultiDisplayRouting()
    }

    private func recomputeMultiDisplayRouting() {
        let connectedKeys = latestSnapshot.identifiedDisplayUUIDs
        let activeKeys = TaskbarDisplaySet.activeDisplayKeys(
            connectedKeys: connectedKeys,
            excludedMultiDisplayKeys: excludedMultiDisplayUUIDs
        )
        let nextActive = activeKeys.isEmpty ? table.connectedUUIDs : Set(activeKeys)
        let nextFallback = TaskbarDisplaySet.fallbackDisplayUUID(
            connectedKeys: connectedKeys,
            primaryUUID: table.primaryUUID,
            excludedMultiDisplayKeys: excludedMultiDisplayUUIDs
        )
        if activeMultiDisplayUUIDs != nextActive {
            activeMultiDisplayUUIDs = nextActive
        }
        if fallbackMultiDisplayUUID != nextFallback {
            fallbackMultiDisplayUUID = nextFallback
        }
    }
}
