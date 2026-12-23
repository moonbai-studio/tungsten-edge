import CoreGraphics
import Foundation

struct DragCapsulePress {
    private(set) var hasDragged = false
    mutating func begin() { hasDragged = false }
    mutating func consume() { hasDragged = true }
}

enum DragCapsuleDrop {
    struct Geometry: Equatable {
        let visibleRect: CGRect
        let hitRect: CGRect
        let screenRect: CGRect
        let scale: CGFloat

        func iconRect(slot: Int) -> CGRect {
            let pose = DrawerCapsulePaging.restPose(slot: slot)
            return CGRect(x: visibleRect.midX + pose.x * scale - pose.size * scale / 2,
                          y: visibleRect.midY - pose.y * scale - pose.size * scale / 2,
                          width: pose.size * scale, height: pose.size * scale)
        }

        var miniRect: CGRect {
            let offset = (DrawerCapsulePreviewMetrics.iconSize + DrawerCapsulePreviewMetrics.gridSpacing) * scale / 2
            return CGRect(x: visibleRect.midX + offset, y: visibleRect.midY - offset, width: 0, height: 0)
        }

        func cell(at point: CGPoint) -> Int? {
            guard screenRect.contains(point) else { return nil }
            if hitRect.contains(point) {
                return (point.y < hitRect.midY ? 2 : 0) + (point.x >= hitRect.midX ? 1 : 0)
            }
            let tolerance = 8 * scale
            let miniHit = CGRect(x: hitRect.midX, y: hitRect.minY - tolerance,
                                 width: hitRect.width / 2 + tolerance,
                                 height: hitRect.height / 2 + tolerance)
            return miniHit.contains(point) ? 3 : nil
        }
    }

    struct Input {
        let members: [String]
        let visible: [String]
        let page: Int
        let geometry: Geometry
    }

    enum Action: Equatable {
        case cancel, returnToSource, swap(String), endVisible, endHidden
    }

    struct Result: Equatable {
        let action: Action
        let order: [String]
        let oldVisible: [String]
        let visible: [String]
        let targetSlot: Int?
        let targetRect: CGRect?
        let toScale: CGFloat
        let toOpacity: Float

        var changesOrder: Bool {
            switch action {
            case .swap, .endVisible, .endHidden: return true
            case .cancel, .returnToSource: return false
            }
        }

        var canRegrab: Bool { action == .returnToSource || isSwap }
        private var isSwap: Bool { if case .swap = action { return true }; return false }

        func rect(in geometry: Geometry) -> CGRect? {
            if action == .endHidden { return geometry.miniRect }
            return targetSlot.map { geometry.iconRect(slot: $0) }
        }
    }

    static func resolve(id: String, point: CGPoint, input: Input, returningOnly: Bool = false) -> Result {
        let visibleSet = Set(input.visible)
        let currentVisible = input.members.filter { visibleSet.contains($0) }
        func result(_ action: Action, order: [String], slot: Int?, opacity: Float = 1) -> Result {
            let target = slot.map { input.geometry.iconRect(slot: $0) }
            return Result(action: action, order: order, oldVisible: input.visible,
                          visible: order.filter { visibleSet.contains($0) }, targetSlot: slot,
                          targetRect: action == .endHidden ? input.geometry.miniRect : target,
                          toScale: slot.map { DrawerCapsulePaging.restPose(slot: $0).size
                              / DrawerCapsulePreviewMetrics.iconSize } ?? DragLandingPlan.stashScale,
                          toOpacity: opacity)
        }
        guard input.page >= 0, let index = currentVisible.firstIndex(of: id),
              (0..<3).contains(index - input.page * 3) else {
            return result(.cancel, order: input.members, slot: nil)
        }
        let sourceSlot = index - input.page * 3
        func bounce() -> Result { result(.returnToSource, order: input.members, slot: sourceSlot) }
        guard !returningOnly, let cell = input.geometry.cell(at: point) else { return bounce() }
        if cell < 3 {
            let targetIndex = input.page * 3 + cell
            guard cell != sourceSlot, input.visible.indices.contains(targetIndex) else { return bounce() }
            let targetID = input.visible[targetIndex]
            guard targetID != id, currentVisible.indices.contains(targetIndex), currentVisible[targetIndex] == targetID,
                  let from = input.members.firstIndex(of: id),
                  let to = input.members.firstIndex(of: targetID) else { return bounce() }
            var order = input.members
            order.swapAt(from, to)
            return result(.swap(targetID), order: order, slot: cell)
        }
        guard currentVisible.count > (input.page + 1) * 3 else { return bounce() }
        let order = DrawerAppDrop.order(existing: input.members, dropped: [id], placement: .end)
        let nextVisible = order.filter { visibleSet.contains($0) }
        guard let nextIndex = nextVisible.firstIndex(of: id) else { return bounce() }
        let slot = nextIndex - input.page * 3
        return (3...6).contains(slot)
            ? result(.endVisible, order: order, slot: slot)
            : result(.endHidden, order: order, slot: nil, opacity: 0)
    }

    static func canBegin(cell: Int, hasApp: Bool, alwaysOpensDrawer: Bool,
                         drawerOpen: Bool, launching: Bool, resting: Bool) -> Bool {
        (0..<3).contains(cell) && hasApp && !alwaysOpensDrawer && !drawerOpen && !launching && resting
    }

    static func flight(from: CGPoint, fromScale: CGFloat, result: Result,
                       panelFrame: CGRect) -> DragLandingFlight? {
        guard let rect = result.targetRect, panelFrame.width > 0 else { return nil }
        let to = CGPoint(x: rect.midX - panelFrame.minX, y: panelFrame.maxY - rect.midY)
        let travel = hypot(to.x - from.x, to.y - from.y)
        guard travel >= DragLandingPlan.minimumTravel || abs(fromScale - result.toScale) > 0.001
                || result.toOpacity != 1 else { return nil }
        return DragLandingFlight(from: from, to: to, fromScale: fromScale, toScale: result.toScale,
                                 duration: DragLandingPlan.duration(travel: travel),
                                 curve: DragLandingPlan.curve(travel: travel), toOpacity: result.toOpacity)
    }
}
