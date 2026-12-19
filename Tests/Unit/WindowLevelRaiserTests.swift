import AppKit
import XCTest

@testable import macos_dock_cc_v2

/// 私有抬层（压过系统 Dock）的映射与开关语义。真正写 WindowServer 的调用点都在
/// 主线程的面板生命周期里，这里只锁纯逻辑：映射区间、相对顺序、钳位、开关极性。
@MainActor
final class WindowLevelRaiserTests: XCTestCase {
    /// 1010 必须高于 Dock 自己的层级（20）与 screenSaver 档（1000）——这是整个机制的存在理由。
    func testBaseLevelSitsAboveTheDockAndScreenSaver() {
        XCTAssertGreaterThan(WindowLevelRaiser.baseCGSLevel, 20)
        XCTAssertGreaterThan(WindowLevelRaiser.baseCGSLevel, Int32(CGWindowLevelForKey(.screenSaverWindow)))
    }

    /// 但不能贴到整型上限：截屏 / Mission Control 会把 shielding 档以上的窗口一并收进去。
    func testBaseLevelStaysBelowShieldingRange() {
        XCTAssertLessThan(WindowLevelRaiser.baseCGSLevel, Int32.max - 1000)
    }

    /// `.floating` 是映射原点（所有面板的创建层级）。
    func testFloatingMapsToBase() {
        XCTAssertEqual(WindowLevelRaiser.cgsLevel(for: .floating), WindowLevelRaiser.baseCGSLevel)
    }

    /// 抬高的抽屉 / 载体按 NSWindow 层级的差等距上移：谁压谁的关系逐字保留。
    func testRaisedDrawerAndCarrierKeepTheirRelativeOrder() {
        let floating = WindowLevelRaiser.cgsLevel(for: .floating)
        let drawer = WindowLevelRaiser.cgsLevel(for: PanelLevel.raisedDrawer)
        let carrier = WindowLevelRaiser.cgsLevel(for: PanelLevel.carrier)
        XCTAssertEqual(drawer, floating + Int32(PanelLevel.raisedDrawer.rawValue - NSWindow.Level.floating.rawValue))
        XCTAssertGreaterThan(drawer, floating)
        XCTAssertGreaterThan(carrier, drawer)
    }

    /// `DOCK_PANEL_LEVEL` 实验值可以塞任意原始层级；映射不得溢出（钳位到 Int32 两端）。
    func testExtremeRawLevelsClampInsteadOfOverflowing() {
        // 原始值先钳到 ±1_000_000（`Int.min - 3` 会直接陷阱），再等距上移。
        XCTAssertEqual(WindowLevelRaiser.cgsLevel(for: NSWindow.Level(rawValue: Int.max)), 1_001_007)
        XCTAssertEqual(WindowLevelRaiser.cgsLevel(for: NSWindow.Level(rawValue: Int.min)), -998_993)
        XCTAssertEqual(WindowLevelRaiser.cgsLevel(for: NSWindow.Level(rawValue: 0)), 1007)
    }

    /// 开关极性（kill switch：默认开，`=0` 关）。环境变量只在进程启动时读一次，
    /// 所以这里直接验证语义而不是改进程环境。
    func testKillSwitchPolarity() {
        XCTAssertTrue(DebugSwitch.aboveDockLevel.isEnabled(in: [:]))                       // 未设置 = 开
        XCTAssertTrue(DebugSwitch.aboveDockLevel.isEnabled(in: ["DOCK_ABOVE_DOCK_LEVEL": "1"]))
        XCTAssertFalse(DebugSwitch.aboveDockLevel.isEnabled(in: ["DOCK_ABOVE_DOCK_LEVEL": "0"]))
    }

    /// 一扇真的面板：私有符号可用时就该抬得上去（返回 YES），且登记表认这扇窗。
    /// 符号缺失的机器上只验证不崩——机制整体退回 `.floating`。
    func testRealPanelGetsRaisedWhenSupported() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        XCTAssertGreaterThan(panel.windowNumber, 0)
        if WindowLevelRaiser.isSupported {
            XCTAssertTrue(WindowLevelRaiser.raiseAboveDock(panel))
        } else {
            XCTAssertFalse(WindowLevelRaiser.raiseAboveDock(panel))
        }
        WindowLevelRaiser.forget(windowNumber: panel.windowNumber)
        panel.orderOut(nil)
    }

    /// **端到端**：抬过之后，WindowServer 眼里这扇窗的层级（`kCGWindowLayer`）真的是 1010——
    /// 高于系统 Dock 的 20。读回不过关，前面的映射再漂亮也是空的。
    func testRaisedPanelReportsItsCGSLevelBackFromWindowServer() throws {
        try XCTSkipUnless(WindowLevelRaiser.isSupported, "private CGS symbols unavailable")
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 40, height: 20),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .floating
        // 先上台再抬：窗口首次 order-in 时 WindowServer 按 AppKit 层级初始化，
        // 之前写的会被打回（实测打回 .floating=3）——抬层必须排在 order-in 之后。
        panel.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(WindowLevelRaiser.raiseAboveDock(panel))

        let windowNumber = panel.windowNumber
        var reportedLayer: Int?
        // 合成是异步的：轮询几次，给 WindowServer 留出生效时间。
        for attempt in 0..<40 {
            reportedLayer = Self.onScreenLayer(forWindowNumber: windowNumber)
            if reportedLayer == Int(WindowLevelRaiser.baseCGSLevel) { break }
            if attempt < 39 { usleep(50_000) }   // 50ms
        }
        WindowLevelRaiser.forget(windowNumber: windowNumber)
        panel.orderOut(nil)
        panel.close()

        XCTAssertEqual(reportedLayer, Int(WindowLevelRaiser.baseCGSLevel),
                       "panel did not report the raised level from WindowServer")
    }

    /// `kCGWindowLayer` 就是 WindowServer 手里的窗口层级（Dock 报 20、菜单栏更高）。
    private static func onScreenLayer(forWindowNumber windowNumber: Int) -> Int? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in list {
            guard (info[kCGWindowNumber as String] as? Int) == windowNumber else { continue }
            return info[kCGWindowLayer as String] as? Int
        }
        return nil
    }

    /// 没有活窗时 reassertAll 只是把登记表剪空，不崩、不写 IPC。
    func testReassertAllWithNoLiveWindowsIsANoOp() {
        WindowLevelRaiser.reassertAll()
        XCTAssertTrue(true)
    }
}
