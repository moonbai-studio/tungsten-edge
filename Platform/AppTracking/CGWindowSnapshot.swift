import CoreGraphics
import Foundation

private protocol InventoryCGWindowRow {
    var layer: Int? { get }
    var number: Int? { get }
    var ownerPID: Int? { get }
    var isOnScreen: Bool { get }
    var alpha: Double? { get }
    var bounds: CGRect? { get }
}

extension CGWindowList.Row: InventoryCGWindowRow {
    fileprivate var layer: Int? { number(for: kCGWindowLayer) as? Int }
    fileprivate var number: Int? { number(for: kCGWindowNumber) as? Int }
    fileprivate var ownerPID: Int? { number(for: kCGWindowOwnerPID) as? Int }
    fileprivate var isOnScreen: Bool { (number(for: kCGWindowIsOnscreen) as? Bool) == true }
    fileprivate var alpha: Double? { number(for: kCGWindowAlpha)?.doubleValue }
}

private struct SwiftInventoryCGWindowRow: InventoryCGWindowRow {
    let info: [String: Any]

    var layer: Int? { info[kCGWindowLayer as String] as? Int }
    var number: Int? { info[kCGWindowNumber as String] as? Int }
    var ownerPID: Int? { info[kCGWindowOwnerPID as String] as? Int }
    var isOnScreen: Bool { (info[kCGWindowIsOnscreen as String] as? Bool) == true }
    var alpha: Double? { (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue }
    var bounds: CGRect? {
        guard let dictionary = info[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGWindowList.Row.rectangle(from: dictionary)
    }
}

struct AppTrackerCGWindowSnapshot: Equatable {
    let allWindowIDs: Set<CGWindowID>
    let onScreenWindowIDs: Set<CGWindowID>
    /// 按属主 pid 分组的 layer-0 窗口 id（影子标签池用：CG(pid) − AX 暴露集 = order-out 后台标签）。
    let windowIDsByPID: [pid_t: Set<CGWindowID>]
    /// AX inventory 没有透明度属性；按同轮 CG window id 补齐，供 admission 的 alpha=0 过滤使用。
    let alphaByWindowID: [CGWindowID: Double]
    /// layer-0 窗口的 `kCGWindowBounds`（Quartz 全局坐标）。多屏 ④ 的 5s tick 用它给**所有**座位
    /// 重算「在哪块屏」——包括被跳读门控跳过、没有 AX 读的 pid。只做屏归属，不替代 AX 帧。
    let boundsByWindowID: [CGWindowID: CGRect]
    /// Windows below the normal layer (`kCGWindowLayer < 0`): desktop widgets, wallpaper surfaces.
    /// A veto-only set for admission — none of these ids appear in the layer-0 fields above.
    /// Empty on a failed capture, so that round cannot veto anything.
    let belowNormalLayerWindowIDs: Set<CGWindowID>
    /// CG 查询本身失败（返回 nil）。与「真的没有 layer-0 窗口」是两回事：任何拿本快照当
    /// 「没变化」判据的门控（周期跳读、补扫门控）见此标志必须放弃跳过、走全量路径。
    /// 既有消费方不读它，失败时的下游行为与从前逐位一致。
    let captureFailed: Bool
    /// All window IDs across every CG layer (including `layer > 0` and `layer < 0`) from the same
    /// `.optionAll` full capture. Matches the exact ID universe of `CGWindowListCreate(.optionAll)`
    /// so fresh captures prime the title-reuse all-IDs cache without a second CG IPC call or race.
    let allLayerWindowIDs: Set<CGWindowID>
    let layerByWindowID: [CGWindowID: Int]
    let diagnosticOnScreenWindowIDs: Set<CGWindowID>

    init(
        allWindowIDs: Set<CGWindowID>,
        onScreenWindowIDs: Set<CGWindowID>,
        windowIDsByPID: [pid_t: Set<CGWindowID>],
        alphaByWindowID: [CGWindowID: Double],
        boundsByWindowID: [CGWindowID: CGRect] = [:],
        belowNormalLayerWindowIDs: Set<CGWindowID> = [],
        allLayerWindowIDs: Set<CGWindowID>? = nil,
        captureFailed: Bool = false,
        layerByWindowID: [CGWindowID: Int] = [:],
        diagnosticOnScreenWindowIDs: Set<CGWindowID> = []
    ) {
        self.allWindowIDs = allWindowIDs
        self.onScreenWindowIDs = onScreenWindowIDs
        self.windowIDsByPID = windowIDsByPID
        self.alphaByWindowID = alphaByWindowID
        self.boundsByWindowID = boundsByWindowID
        self.belowNormalLayerWindowIDs = belowNormalLayerWindowIDs
        self.allLayerWindowIDs = allLayerWindowIDs ?? allWindowIDs.union(belowNormalLayerWindowIDs)
        self.captureFailed = captureFailed
        self.layerByWindowID = layerByWindowID
        self.diagnosticOnScreenWindowIDs = diagnosticOnScreenWindowIDs
    }

    static var failed: AppTrackerCGWindowSnapshot {
        AppTrackerCGWindowSnapshot(
            allWindowIDs: [],
            onScreenWindowIDs: [],
            windowIDsByPID: [:],
            alphaByWindowID: [:],
            boundsByWindowID: [:],
            captureFailed: true
        )
    }

    static func capture(includeDiagnosticDetails: Bool = false) -> AppTrackerCGWindowSnapshot {
        parse(
            cgWindowInfo: CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID),
            includeDiagnosticDetails: includeDiagnosticDetails
        )
    }

    static func captureOnScreenWindowIDs() -> Set<CGWindowID>? {
        layerZeroWindowIDsOrNil(in: CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ))
    }

    /// Captures all raw CGWindowIDs from `CGWindowListCreate(.optionAll, kCGNullWindowID)` via
    /// the C bridge without touching `CFGetTypeID` or Swift/ObjC bridging. Returns `nil` when the
    /// WindowServer API returns `NULL` or allocation fails so callers immediately fall back to a
    /// fresh full capture.
    static func captureAllRawWindowIDs() -> Set<CGWindowID>? {
        copyRawWindowIDs(inlineCapacity: 2048) { inlineBuf, capacity, heapBuf in
            cg_copy_all_raw_window_ids(inlineBuf, capacity, heapBuf)
        }
    }

    static func extractRawWindowIDs(from array: CFArray?, inlineCapacity: Int = 2048) -> Set<CGWindowID>? {
        copyRawWindowIDs(inlineCapacity: inlineCapacity) { inlineBuf, capacity, heapBuf in
            cg_extract_raw_window_ids(array, inlineBuf, capacity, heapBuf)
        }
    }

    private static func copyRawWindowIDs(
        inlineCapacity: Int,
        fetch: (UnsafeMutablePointer<UInt32>?, Int, UnsafeMutablePointer<UnsafeMutablePointer<UInt32>?>) -> Int64
    ) -> Set<CGWindowID>? {
        var result: Set<CGWindowID>?
        let cap = max(0, inlineCapacity)
        _ = ContiguousArray<UInt32>(unsafeUninitializedCapacity: cap) { buf, initializedCount in
            var heapBuffer: UnsafeMutablePointer<UInt32>?
            let count = fetch(cap > 0 ? buf.baseAddress : nil, cap, &heapBuffer)
            defer {
                if let heapBuffer { free(heapBuffer) }
            }
            guard count >= 0 else {
                initializedCount = 0
                return
            }
            let total = Int(count)
            var ids = Set<CGWindowID>()
            ids.reserveCapacity(total)
            if let heapBuffer {
                initializedCount = 0
                for index in 0..<total {
                    ids.insert(CGWindowID(heapBuffer[index]))
                }
            } else {
                initializedCount = total
                for index in 0..<total {
                    ids.insert(CGWindowID(buf[index]))
                }
            }
            result = ids
        }
        return result
    }

    /// Distinguishes API failure (`nil`) from a genuinely empty window list (`[]`) so consecutive
    /// probe failures never compare equal (`[] == []`).
    static func layerZeroWindowIDsOrNil(in windowInfo: CFArray?) -> Set<CGWindowID>? {
        guard let rows = CGWindowList(windowInfo) else { return nil }
        var ids: Set<CGWindowID> = []
        for row in rows {
            guard row.layer == 0, let number = row.number, let id = CGWindowID(exactly: number) else { continue }
            ids.insert(id)
        }
        return ids
    }

    static func layerZeroWindowIDs(in windowInfo: CFArray?) -> Set<CGWindowID> {
        layerZeroWindowIDsOrNil(in: windowInfo) ?? []
    }

    static func parse(
        cgWindowInfo: CFArray?,
        includeDiagnosticDetails: Bool = false
    ) -> AppTrackerCGWindowSnapshot {
        guard let rows = CGWindowList(cgWindowInfo) else { return .failed }
        return parseRows(rows, includeDiagnosticDetails: includeDiagnosticDetails)
    }

    static func parse(_ windowInfo: [[String: Any]], includeDiagnosticDetails: Bool = false) -> AppTrackerCGWindowSnapshot {
        parseRows(windowInfo.lazy.map(SwiftInventoryCGWindowRow.init), includeDiagnosticDetails: includeDiagnosticDetails)
    }

    private static func parseRows<Rows: Sequence>(
        _ rows: Rows,
        includeDiagnosticDetails: Bool
    ) -> AppTrackerCGWindowSnapshot where Rows.Element: InventoryCGWindowRow {
        var allWindowIDs: Set<CGWindowID> = []
        var onScreenWindowIDs: Set<CGWindowID> = []
        var windowIDsByPID: [pid_t: Set<CGWindowID>] = [:]
        var alphaByWindowID: [CGWindowID: Double] = [:]
        var boundsByWindowID: [CGWindowID: CGRect] = [:]
        var belowNormalLayerWindowIDs: Set<CGWindowID> = []
        var allLayerWindowIDs: Set<CGWindowID> = []
        var layerByWindowID: [CGWindowID: Int] = [:]
        var diagnosticOnScreenWindowIDs: Set<CGWindowID> = []

        for row in rows {
            let layer = row.layer
            guard let number = row.number, let windowID = CGWindowID(exactly: number) else { continue }
            // Malformed rows lacking an integer layer are ignored (locked by CGWindowSnapshotTests);
            // real WindowServer rows always carry kCGWindowLayer.
            if layer != nil {
                allLayerWindowIDs.insert(windowID)
            }
            if !includeDiagnosticDetails, (layer ?? 1) > 0 { continue }
            let isOnScreen = (includeDiagnosticDetails || layer == 0) && row.isOnScreen
            if includeDiagnosticDetails {
                layerByWindowID[windowID] = layer
                if isOnScreen {
                    diagnosticOnScreenWindowIDs.insert(windowID)
                }
            }
            guard let layer else { continue }
            if layer < 0 {
                belowNormalLayerWindowIDs.insert(windowID)
                continue
            }
            guard layer == 0 else { continue }
            allWindowIDs.insert(windowID)
            if isOnScreen {
                onScreenWindowIDs.insert(windowID)
            }
            if let pid = row.ownerPID, let ownerPID = pid_t(exactly: pid) {
                windowIDsByPID[ownerPID, default: []].insert(windowID)
            }
            if let alpha = row.alpha {
                alphaByWindowID[windowID] = alpha
            }
            if let rect = row.bounds {
                boundsByWindowID[windowID] = rect
            }
        }

        return AppTrackerCGWindowSnapshot(
            allWindowIDs: allWindowIDs,
            onScreenWindowIDs: onScreenWindowIDs,
            windowIDsByPID: windowIDsByPID,
            alphaByWindowID: alphaByWindowID,
            boundsByWindowID: boundsByWindowID,
            belowNormalLayerWindowIDs: belowNormalLayerWindowIDs,
            allLayerWindowIDs: allLayerWindowIDs,
            layerByWindowID: layerByWindowID,
            diagnosticOnScreenWindowIDs: diagnosticOnScreenWindowIDs
        )
    }
}
