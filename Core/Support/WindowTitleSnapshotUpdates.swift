import Combine
import Foundation

@MainActor
final class LaunchPresentation: ObservableObject {
    @Published fileprivate(set) var bundleIDs: Set<String> = []
}

@MainActor
final class DrawerRuntimePresentation: ObservableObject {
    let launches = LaunchPresentation()
    @Published private(set) var windowBacked: Set<String> = []
    private var realWindowBundleIDs: Set<String> = []

    func updateLaunching(_ ids: Set<String>) {
        guard ids != launches.bundleIDs else { return }
        launches.bundleIDs = ids
        refreshWindowGate()
    }

    fileprivate func updateWindows(_ items: [StripItem]) {
        let next = Set(items.lazy.filter { !$0.isAppLevelFallback }.compactMap(\.bundleIdentifier))
        guard next != realWindowBundleIDs else { return }
        realWindowBundleIDs = next
        refreshWindowGate()
    }

    private func refreshWindowGate() {
        var next = realWindowBundleIDs.intersection(launches.bundleIDs)
        if realWindowBundleIDs.contains(FinderTaskbarPolicy.bundleID) {
            next.insert(FinderTaskbarPolicy.bundleID)
        }
        guard next != windowBacked else { return }
        windowBacked = next
    }
}

@MainActor
final class WindowTitleSnapshotUpdates: ObservableObject {
    let drawerPresentation = DrawerRuntimePresentation()
    @Published private(set) var snapshot: DockSnapshot = .empty
    private(set) var heldTitles: [String: String] = [:]
    private(set) var suppressedSnapshotCount = 0
    private(set) var lastSuppressedChipIDs: Set<String> = []

    private var settle = WindowTitleSettle()
    private var lastPresentedSnapshot: DockSnapshot = .empty
    private let layoutUpdates = CurrentValueSubject<[WindowID], Never>([])

    var layoutWindowIDs: AnyPublisher<[WindowID], Never> { layoutUpdates.eraseToAnyPublisher() }
    var nextReleaseAt: TimeInterval? { settle.nextReleaseAt }

    func update(
        _ next: DockSnapshot,
        now: TimeInterval,
        settleEnabled: Bool,
        messagingBundleIDs: [String],
        willChangePresentation: () -> Void
    ) {
        let rawChanged = snapshot != next
        var nextHeld: [String: String] = [:]
        let items = settleEnabled || rawChanged ? StripItem.items(from: next) : []
        if settleEnabled {
            var titles: [String: String] = [:]
            for item in items where !item.isAppLevelFallback {
                titles[item.id] = item.title
            }
            nextHeld = settle.observe(rawTitles: titles, now: now)
        }

        let heldChanged = heldTitles != nextHeld
        let suppressed = rawChanged && !heldChanged
            ? Self.suppressibleChipIDs(from: lastPresentedSnapshot, current: snapshot, to: next,
                                      heldTitles: nextHeld, messagingBundleIDs: messagingBundleIDs)
            : nil
        let presentationChanged = heldChanged || (rawChanged && suppressed == nil)

        if presentationChanged { willChangePresentation() }
        if heldChanged { heldTitles = nextHeld }
        if rawChanged {
            snapshot = next
            drawerPresentation.updateWindows(items)
        }
        if presentationChanged { lastPresentedSnapshot = next }
        if rawChanged && presentationChanged { layoutUpdates.send(next.orderedWindowIDs) }
        if let suppressed {
            suppressedSnapshotCount += 1
            lastSuppressedChipIDs = suppressed
        }
    }

    nonisolated private static func suppressibleChipIDs(
        from previous: DockSnapshot,
        current: DockSnapshot,
        to next: DockSnapshot,
        heldTitles: [String: String],
        messagingBundleIDs: [String]
    ) -> Set<String>? {
        guard !heldTitles.isEmpty, previous.orderedWindowIDs == next.orderedWindowIDs,
              previous.windows.count == next.windows.count else { return nil }
        var changedChipIDs: Set<String> = []
        for (id, record) in next.windows {
            guard var old = previous.windows[id] else { return nil }
            let rawTitleChanged = current.windows[id]?.title != record.title
            if old.title != record.title || rawTitleChanged {
                guard heldTitles[record.groupID] != nil else { return nil }
                // Raw titles can still change messaging main-window selection and Finder Trash absorption.
                if let bundleID = record.bundleIdentifier,
                   bundleID == FinderTaskbarPolicy.bundleID || messagingBundleIDs.contains(bundleID) { return nil }
                old.title = record.title
                if rawTitleChanged { changedChipIDs.insert(record.groupID) }
            }
            guard old == record else { return nil }
        }
        return changedChipIDs.isEmpty ? nil : changedChipIDs
    }
}
