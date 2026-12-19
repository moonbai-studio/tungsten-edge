import AppKit
import Foundation
import os

/// 把悬浮面板的 WindowServer 层级抬到**系统 Dock 之上**——私有 CGS 接口的唯一用途。
///
/// **问题**：所有面板都是 `NSPanel`，`NSWindow.Level` 的公开档位最高只到 `.statusBar`(25)，
/// 而系统 Dock 的层级是 20，且它唤出时的全屏唤醒动画层级更高——鼠标移到底部边缘唤出
/// 系统 Dock，Dock 直接盖住任务条；全屏空间切换时 WindowServer 重算排序，也可能把 Dock
/// 又排回来。公开 API 无解，只能走私有接口（官网直发，不进 App Store）。
///
/// **做法**（dlsym 私有符号，加载与判空见 `App/Scenes/DockGlassRuntimeBridge.m`）：
/// `CGSSetWindowLevel(cid, wid, 1010)` 直接写窗口的 WindowServer 层级——高于 Dock(20) 与
/// screenSaver(1000) 档，又远低于截屏 / Mission Control 会一并收进去的 shielding 档
/// （约 `INT32_MAX-19`）；层级数值不取整型上限正是为此。另读-改-写打上
/// `kCGSIgnoreForExposeTagBit`，面板像系统 Dock 一样不进 Expose / Mission Control。
///
/// **相对顺序必须保住**：`cgsLevel(for:)` 把 NSWindow 层级等距映射上去
/// （`.floating` 到 1010，`.statusBar` 到 1032，carrier 到 1033……），抽屉 / 弹窗 / 气泡 /
/// 拖拽载体之间谁压谁，与映射前逐字一致。**每写一次 `panel.level` 都要重新映射一次**，
/// 否则 NSWindow 层级与 WindowServer 层级分叉，抽屉会掉到任务条后面（本类的调用点清单即为此）。
///
/// WindowServer 在空间切换 / 屏幕参数变化时会重算层级，所以这两条通知到来时
/// `reassertAll()` 把登记过的窗口按原值重设一遍。
///
/// 兜底：`DOCK_ABOVE_DOCK_LEVEL=0` 整体退回 `.floating` 老行为；私有符号取不到（老系统 /
/// 苹果改名）时同样退回，只当没这个机制，不会崩。
@MainActor
enum WindowLevelRaiser {
    /// 1010：高于 Dock(20) 与 screenSaver(1000) 档，低于 shielding / cursor 档。
    /// 参照社区实测区间 1000-2000。
    static let baseCGSLevel: Int32 = 1010

    private static let logger = Logger(
        subsystem: "com.caye.macosdockcc.v2",
        category: "window-level"
    )

    static let isEnabled = DebugSwitch.aboveDockLevel.isEnabled(in: ProcessInfo.processInfo.environment)

    /// windowNumber 到上次映射写进去的 CGS 层级；空间切换时按这张表重设。
    /// 只登记**我们主动抬过**的窗口，设置窗口之类的普通窗口永远不进表。
    private static var raisedLevels: [Int: Int32] = [:]

    /// 私有符号是否可用（取不到则调用方保持 `.floating` 老行为）。
    static var isSupported: Bool { TEDockWindowLevelCanRaise() }

    /// 把 NSWindow 层级等距映射到 Dock 之上的区间，保持面板之间的相对顺序。
    /// `.floating`(3) 到 1010；`.statusBar`(25) 到 1032；carrier(26) 到 1033。
    /// 真实层级都在 [-100, 3000] 内；`DOCK_PANEL_LEVEL` 实验值可能塞进任意 Int，
    /// 所以原始值先钳到离溢出很远的区间再做减法（`Int.min - 3` 会直接陷阱）。
    static func cgsLevel(for level: NSWindow.Level) -> Int32 {
        let raw = min(max(level.rawValue, -1_000_000), 1_000_000)
        return baseCGSLevel + Int32(clamping: raw - NSWindow.Level.floating.rawValue)
    }

    /// 升一扇窗。**幂等**，重复调用只是一次廉价 IPC。返回是否真的写了进去——
    /// 开关关着 / 符号缺失 / 窗口号非法则 false，调用方无需处理。
    @discardableResult
    static func raiseAboveDock(_ window: NSWindow) -> Bool {
        guard isEnabled else { return false }
        return raiseWindowNumber(window.windowNumber, level: window.level)
    }

    /// 按窗口号抬层：调用方只有窗口号、拿不到 NSWindow 时用（跨模块的载体回调即是）。
    /// `level` 由调用方给出——映射后必须仍高于任务条（载体传 `PanelLevel.carrier`）。
    @discardableResult
    static func raiseWindowNumber(_ windowNumber: Int, level: NSWindow.Level) -> Bool {
        guard isEnabled, windowNumber > 0 else { return false }
        let cgs = cgsLevel(for: level)
        raisedLevels[windowNumber] = cgs
        guard TEDockWindowLevelRaise(windowNumber, Int(cgs)) else {
            logger.error("[window-level] raise failed window=\(windowNumber, privacy: .public) level=\(cgs, privacy: .public)")
            return false
        }
        // Expose 豁免失败只是不进 Mission Control，层级已经生效，不影响主路径。
        if !TEDockWindowLevelIgnoreForExpose(windowNumber) {
            logger.error("[window-level] expose tag failed window=\(windowNumber, privacy: .public)")
        }
        return true
    }

    /// 空间切换 / 屏幕参数变化后重设所有登记窗口——WindowServer 这时会重算层级，
    /// 不补一遍，用一会儿又被 Dock 盖回去。窗口号会被系统回收复用，所以每轮先对着
    /// `NSApp.windows` 剪一次登记表：死号不会落到复用到同号的别人窗上。
    static func reassertAll() {
        guard isEnabled else { return }
        let live = Set((NSApp?.windows ?? []).compactMap { $0.windowNumber > 0 ? $0.windowNumber : nil })
        raisedLevels = raisedLevels.filter { live.contains($0.key) }
        guard !raisedLevels.isEmpty else { return }
        for (windowNumber, level) in raisedLevels where !TEDockWindowLevelRaise(windowNumber, Int(level)) {
            logger.error("[window-level] reassert failed window=\(windowNumber, privacy: .public) level=\(level, privacy: .public)")
        }
    }

    /// 面板销毁时摘掉登记（窗口号复用前最后一道闸）。不调也无妨：
    /// `reassertAll()` 每轮都会对着活窗剪表。
    static func forget(windowNumber: Int) {
        raisedLevels.removeValue(forKey: windowNumber)
    }
}
