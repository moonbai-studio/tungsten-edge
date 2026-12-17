import Foundation

/// 多屏任务条的单元集合纯判定（③④，2026-09-02）。编排层据此决定要建 / 拆哪些
/// `PanelCoordinator` 单元。**按 display UUID 记屏，永不按 `NSScreen.screens` 序号。**
enum TaskbarDisplaySet {
    struct Diff: Equatable {
        /// 顺序与 `current` 一致。
        let added: [String]
        /// 顺序与 `previous` 一致。
        let removed: [String]
        /// 顺序与 `current` 一致。
        let kept: [String]
    }

    static func diff(previous: [String], current: [String]) -> Diff {
        let previousSet = Set(previous)
        let currentSet = Set(current)
        return Diff(
            added: current.filter { !previousSet.contains($0) },
            removed: previous.filter { !currentSet.contains($0) },
            kept: current.filter { previousSet.contains($0) }
        )
    }

    /// 多屏模式下实际启用的屏 UUID 列表。若所有在场屏都在排除列表里（例如只剩最后一块屏时它恰好被排除），
    /// 回落为全部 `connectedKeys`，保证任务条不会凭空消失。
    static func activeDisplayKeys(
        connectedKeys: [String],
        excludedMultiDisplayKeys: Set<String>
    ) -> [String] {
        guard !connectedKeys.isEmpty else { return [] }
        let active = connectedKeys.filter { !excludedMultiDisplayKeys.contains($0) }
        return active.isEmpty ? connectedKeys : active
    }

    /// 期望存在的单元 key：①② 恰好一个「跟随设置」的单元（nil），③④ 每块已启用的在场屏一个。
    /// `connectedKeys` 为空时（所有屏都拔了、或 UUID 全读不到）退化为单单元，任务条不会凭空消失。
    static func desiredUnitKeys(
        placement: TaskbarScreenPlacement,
        connectedKeys: [String],
        excludedMultiDisplayKeys: Set<String> = []
    ) -> [String?] {
        guard placement.showsOnEveryDisplay, !connectedKeys.isEmpty else { return [nil] }
        return activeDisplayKeys(
            connectedKeys: connectedKeys,
            excludedMultiDisplayKeys: excludedMultiDisplayKeys
        )
    }

    static func fallbackDisplayUUID(
        connectedKeys: [String],
        primaryUUID: String?,
        excludedMultiDisplayKeys: Set<String>
    ) -> String? {
        let activeKeys = activeDisplayKeys(
            connectedKeys: connectedKeys,
            excludedMultiDisplayKeys: excludedMultiDisplayKeys
        )
        let activeSet = Set(activeKeys)
        if let primaryUUID, activeSet.contains(primaryUUID) {
            return primaryUUID
        }
        return activeKeys.first ?? primaryUUID
    }

    enum SpaceSwitchTarget: Equatable {
        case unit(key: String)
        case singleUnitFallback
        case ignore
    }

    static func spaceSwitchTarget(
        displayUUID: String,
        placement: TaskbarScreenPlacement,
        unitKeys: [String?]
    ) -> SpaceSwitchTarget {
        if unitKeys.contains(where: { $0 == displayUUID }) {
            return .unit(key: displayUUID)
        }
        if placement.showsOnEveryDisplay && unitKeys.contains(where: { $0 != nil }) {
            return .ignore
        }
        return .singleUnitFallback
    }
}
