import AppKit
import Combine
import SwiftUI
import XCTest

@MainActor
final class ManualPanelHostTests: XCTestCase {
    func testFixedInitialPixelsSurviveNestedOverlay() throws {
        guard #available(macOS 13.0, *) else { throw XCTSkip("ImageRenderer requires macOS 13") }
        func bounds<V: View>(_ view: V) throws -> CGRect {
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.cgImage)
            let w = image.width, h = image.height
            var pixels = [UInt8](repeating: 0, count: w * h * 4)
            try pixels.withUnsafeMutableBytes { bytes in
                let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: w, height: h,
                    bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            var result = CGRect.null
            for i in 0..<(w * h) where pixels[4 * i + 3] > 32 {
                result = result.union(CGRect(x: i % w, y: i / w, width: 1, height: 1))
            }
            XCTAssertFalse(result.isNull)
            return result.applying(.init(scaleX: 0.5, y: 0.5))
        }

        for title in ["预览", "Safari", "Studio View", "System Settings", "My Document", "字典"] {
            let initial = try XCTUnwrap(WindowInitialText.resolve(title: title))
            let reference = try bounds(Color.clear.frame(width: 40, height: 54)
                .overlay(alignment: .bottomTrailing) {
                    WindowInitialBadge(text: initial, scale: 1).padding(.bottom, 10)
                })
            for card: CGFloat in [72, 62, 51, 40.25, 40] {
                let sizing = ChipLabelSizing(width: FixedLabelLayout.width(forCard: card), isFixed: true)
                let layer = FixedWindowTitle(title: title, color: .black, scale: 1, sizing: sizing, chipID: title)
                let inner = try bounds(layer)
                let nested = try bounds(Color.clear.frame(width: card, height: 54)
                    .overlay(alignment: .leading) { layer })
                XCTAssertEqual(nested.midX, inner.midX, accuracy: 0.5)
                XCTAssertEqual(nested.midY, inner.midY, accuracy: 0.5)
                if card >= 62 {
                    let layout = FixedLabelLayout(sizing.width)
                    XCTAssertGreaterThan(nested.minX, layout.iconCenter + layout.iconSize / 2)
                    XCTAssertEqual(nested.midY, 27, accuracy: 2)
                } else if card == 51 {
                    XCTAssertGreaterThan(nested.midX, card / 2)
                    XCTAssertGreaterThan(nested.midY, 27)
                } else {
                    XCTAssertEqual(nested.maxX, reference.maxX, accuracy: 0.5)
                    XCTAssertEqual(nested.maxY, reference.maxY, accuracy: 0.5)
                    XCTAssertEqual(nested.minX, reference.minX, accuracy: 0.5)
                    XCTAssertEqual(nested.minY, reference.minY, accuracy: 0.5)
                }
            }
        }
    }

    private func makeOffscreenHostWindow(size: CGSize, appearance: NSAppearance.Name = .aqua) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.alphaValue = 0
        window.contentView = NSView(frame: NSRect(origin: .zero, size: size))
        return window
    }

    private func renderHostedBitmap<V: View>(_ view: V, size: CGSize, in window: NSWindow? = nil,
                                             appearance: NSAppearance.Name = .aqua) throws -> NSBitmapImageRep {
        let scale: CGFloat = 2
        let ownedWindow = window == nil
        let targetWindow = window ?? makeOffscreenHostWindow(size: size, appearance: appearance)
        targetWindow.appearance = NSAppearance(named: appearance)
        let current = targetWindow.contentView?.bounds.size ?? .zero
        if size.width > current.width || size.height > current.height {
            let grown = CGSize(width: max(size.width, current.width), height: max(size.height, current.height))
            targetWindow.setContentSize(grown)
            targetWindow.contentView?.frame = NSRect(origin: .zero, size: grown)
        }
        let host = NSHostingView(rootView: view)
        host.appearance = targetWindow.appearance
        host.frame = NSRect(origin: .zero, size: size)
        targetWindow.contentView?.addSubview(host)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        defer {
            host.removeFromSuperview()
            if ownedWindow { targetWindow.close() }
        }
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int((size.width * scale).rounded()),
            pixelsHigh: Int((size.height * scale).rounded()),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.size = size
        host.cacheDisplay(in: NSRect(origin: .zero, size: size), to: rep)
        return rep
    }

    private func alphaBounds(of rep: NSBitmapImageRep, threshold: UInt8 = 32) throws -> CGRect {
        let image = try XCTUnwrap(rep.cgImage)
        let w = image.width, h = image.height
        let scaleX = rep.size.width / CGFloat(w)
        let scaleY = rep.size.height / CGFloat(h)
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        var result = CGRect.null
        for i in 0..<(w * h) where pixels[4 * i + 3] > threshold {
            result = result.union(CGRect(x: i % w, y: i / w, width: 1, height: 1))
        }
        XCTAssertFalse(result.isNull)
        return result.applying(.init(scaleX: scaleX, y: scaleY))
    }

    func testRealHostedFixedInitialTrajectoryMatchesBareIconAcrossScalesAndReversals() throws {
        let titles = ["预览", "Safari", "Studio View", "System Settings", "My Document", "字典", "Inbox", "👩🏽‍💻 Demo"]
        let heights: [CGFloat] = [32, 40, 54, 120]
        let sharedWindow = makeOffscreenHostWindow(size: CGSize(width: 400, height: 200))
        defer { sharedWindow.close() }

        for height in heights {
            let scale = DockPanelHeight(clamping: height).scale
            let cardHeight = ChipPillMetrics.chipHeight * scale
            for title in titles {
                let initial = try XCTUnwrap(WindowInitialText.resolve(title: title))
                // Exact bareIconChip overlay structure from ChipView.swift
                let bareView = VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    Color.clear
                        .frame(width: ChipPillMetrics.cardWidth * scale,
                               height: ChipPillMetrics.bareIconSlot * scale,
                               alignment: .top)
                        .overlay(alignment: .bottomTrailing) {
                            WindowInitialBadge(text: initial, scale: scale)
                                .offset(y: ((ChipPillMetrics.chipHeight - ChipPillMetrics.bareIconSlot) / 2
                                            - WindowInitialBadge.bottomInset) * scale)
                        }
                    Spacer(minLength: 0)
                }
                .frame(width: ChipPillMetrics.cardWidth * scale, height: cardHeight)
                let bareBounds = try alphaBounds(of: try renderHostedBitmap(bareView, size: CGSize(width: ChipPillMetrics.cardWidth * scale, height: cardHeight), in: sharedWindow))

                for card: CGFloat in [84, 72, 62, 51, 40.25, 40.01, 40] {
                    let cardWidth = card * scale
                    let sizing = ChipLabelSizing(width: FixedLabelLayout.width(forCard: card), isFixed: true)
                    let layout = FixedLabelLayout(sizing.width)
                    let hostedFixed = Color.clear
                        .frame(width: cardWidth, height: cardHeight)
                        .overlay(alignment: .leading) {
                            FixedWindowTitle(title: title, color: .black.opacity(0.85), scale: scale, sizing: sizing, chipID: title)
                        }
                    let actual = try alphaBounds(of: try renderHostedBitmap(hostedFixed, size: CGSize(width: cardWidth, height: cardHeight), in: sharedWindow))

                    // Never extends past left edge or right edge of card
                    XCTAssertGreaterThanOrEqual(actual.minX, -0.5, "height=\(height) title=\(title) card=\(card) extended left: \(actual)")
                    XCTAssertLessThanOrEqual(actual.maxX, cardWidth + 0.5, "height=\(height) title=\(title) card=\(card) extended right: \(actual)")

                    if card >= 62 {
                        let iconRight = (layout.iconCenter + layout.iconSize / 2) * scale
                        XCTAssertGreaterThanOrEqual(actual.minX, iconRight - 0.5, "height=\(height) title=\(title) card=\(card) overlapped icon right=\(iconRight): \(actual)")
                        XCTAssertEqual(actual.midY, cardHeight / 2, accuracy: 2.5 * max(1, scale), "height=\(height) title=\(title) card=\(card)")
                    } else if card == 51 {
                        // Halfway: badge is on the right side and moving downward below center
                        XCTAssertGreaterThan(actual.midX, cardWidth / 2, "height=\(height) title=\(title) card=51")
                        XCTAssertGreaterThan(actual.midY, cardHeight / 2, "height=\(height) title=\(title) card=51")
                    } else if card <= 40.25 {
                        // Near zero and exact zero must align with standalone bareIconChip bottom-right
                        XCTAssertEqual(actual.minX, bareBounds.minX, accuracy: 1.0, "height=\(height) title=\(title) card=\(card)")
                        XCTAssertEqual(actual.maxX, bareBounds.maxX, accuracy: 1.0, "height=\(height) title=\(title) card=\(card)")
                        XCTAssertEqual(actual.minY, bareBounds.minY, accuracy: 1.0, "height=\(height) title=\(title) card=\(card)")
                        XCTAssertEqual(actual.maxY, bareBounds.maxY, accuracy: 1.0, "height=\(height) title=\(title) card=\(card)")
                    }
                }
            }
        }

        // Dark mode: white title text must blend into dark ink as the disc appears and match bare icon at 40.
        for title in ["预览", "Studio View", "Inbox"] {
            let initial = try XCTUnwrap(WindowInitialText.resolve(title: title))
            let bareDark = VStack(spacing: 0) {
                Spacer(minLength: 0)
                Color.clear
                    .frame(width: ChipPillMetrics.cardWidth, height: ChipPillMetrics.bareIconSlot, alignment: .top)
                    .overlay(alignment: .bottomTrailing) {
                        WindowInitialBadge(text: initial, scale: 1)
                            .offset(y: (ChipPillMetrics.chipHeight - ChipPillMetrics.bareIconSlot) / 2
                                        - WindowInitialBadge.bottomInset)
                    }
                Spacer(minLength: 0)
            }
            .frame(width: ChipPillMetrics.cardWidth, height: ChipPillMetrics.chipHeight)
            let bareDarkBounds = try alphaBounds(of: try renderHostedBitmap(
                bareDark, size: CGSize(width: 40, height: 54), in: sharedWindow, appearance: .darkAqua))
            for card: CGFloat in [62, 51, 40.25, 40] {
                let sizing = ChipLabelSizing(width: FixedLabelLayout.width(forCard: card), isFixed: true)
                let view = Color.clear.frame(width: card, height: 54).overlay(alignment: .leading) {
                    FixedWindowTitle(title: title, color: .white.opacity(0.92), scale: 1, sizing: sizing, chipID: title)
                }
                let actual = try alphaBounds(of: try renderHostedBitmap(
                    view, size: CGSize(width: card, height: 54), in: sharedWindow, appearance: .darkAqua))
                if card <= 40.25 {
                    XCTAssertEqual(actual.minX, bareDarkBounds.minX, accuracy: 1.0)
                    XCTAssertEqual(actual.maxX, bareDarkBounds.maxX, accuracy: 1.0)
                    XCTAssertEqual(actual.minY, bareDarkBounds.minY, accuracy: 1.0)
                    XCTAssertEqual(actual.maxY, bareDarkBounds.maxY, accuracy: 1.0)
                } else if card == 51 {
                    XCTAssertGreaterThan(actual.midX, card / 2)
                    XCTAssertGreaterThan(actual.midY, 27)
                }
            }
        }

        // Fast reversal on a single live NSHostingView inside ManualPanelHost + PanelHeightResizeModifier
        let defaultsName = "fixed-reversal-pixel-tests.\(UUID())"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let store = AppSettingsStore(defaults: defaults)
        store.setWindowLabelMode(.fixedWidth)
        let presentation = PanelHeightResizePresentation()
        let panel = makePanel(size: NSSize(width: 220, height: 54))
        panel.alphaValue = 0

        struct ReversalProbe: View {
            @ObservedObject var store: AppSettingsStore
            let title: String
            var body: some View {
                let sizing = store.chipLabelSizing
                let cardWidth = sizing.isIconOnly ? ChipPillMetrics.cardWidth : FixedLabelLayout(sizing.width).card
                Group {
                    if sizing.isIconOnly {
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            Color.clear
                                .frame(width: ChipPillMetrics.cardWidth, height: ChipPillMetrics.bareIconSlot, alignment: .top)
                                .overlay(alignment: .bottomTrailing) {
                                    if let initial = WindowInitialText.resolve(title: title) {
                                        WindowInitialBadge(text: initial, scale: 1)
                                            .offset(y: (ChipPillMetrics.chipHeight - ChipPillMetrics.bareIconSlot) / 2 - WindowInitialBadge.bottomInset)
                                    }
                                }
                            Spacer(minLength: 0)
                        }
                        .frame(width: ChipPillMetrics.cardWidth, height: ChipPillMetrics.chipHeight)
                    } else {
                        Color.clear
                            .frame(width: cardWidth, height: ChipPillMetrics.chipHeight)
                            .overlay(alignment: .leading) {
                                FixedWindowTitle(title: title, color: .black.opacity(0.85), scale: 1, sizing: sizing, chipID: title)
                            }
                    }
                }
            }
        }

        let probeTitle = "Studio View"
        let content = NSHostingView(rootView: ReversalProbe(store: store, title: probeTitle)
            .modifier(PanelHeightResizeModifier(presentation: presentation)))
        let host = ManualPanelHost(contentView: content, in: panel)
        defer { panel.close() }

        let session = TaskbarLayoutSession()
        session.prepare = { presentation.kind = $0; host.layoutContent() }
        session.commit = { host.layoutContent() }
        session.release = { _ in presentation.kind = nil }
        store.layoutChangeHandler = { session.change($0, mutation: $1) }

        let token = session.begin(.labelWidth)
        let sequence: [CGFloat] = [131, 84, 72, 62, 51, 40.25, 40, 40.25, 51, 62, 72, 84, 131, 40, 62, 40.01, 40]
        for card in sequence {
            store.setWindowLabelWidth(FixedLabelLayout.width(forCard: card))
            let expectedWidth = card
            XCTAssertEqual(host.fittingSize.width, expectedWidth, accuracy: 0.5, "card=\(card)")
            panel.setContentSize(NSSize(width: expectedWidth, height: 54))
            panel.layoutIfNeeded()
            host.layoutContent()
            content.displayIfNeeded()

            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: Int((expectedWidth * 2).rounded()),
                pixelsHigh: 108,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            rep.size = NSSize(width: expectedWidth, height: 54)
            content.cacheDisplay(in: NSRect(origin: .zero, size: rep.size), to: rep)
            let actual = try alphaBounds(of: rep)

            let freshSizing = ChipLabelSizing(width: FixedLabelLayout.width(forCard: card), isFixed: true, isIconOnly: card == 40)
            let freshView: AnyView = card == 40
                ? AnyView(VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    Color.clear.frame(width: 40, height: 40, alignment: .top)
                        .overlay(alignment: .bottomTrailing) {
                            WindowInitialBadge(text: "SV", scale: 1)
                                .offset(y: (54 - 40) / 2 - WindowInitialBadge.bottomInset)
                        }
                    Spacer(minLength: 0)
                }.frame(width: 40, height: 54))
                : AnyView(Color.clear.frame(width: card, height: 54).overlay(alignment: .leading) {
                    FixedWindowTitle(title: probeTitle, color: .black.opacity(0.85), scale: 1, sizing: freshSizing, chipID: probeTitle)
                })
            let expected = try alphaBounds(of: try renderHostedBitmap(freshView, size: CGSize(width: expectedWidth, height: 54), in: sharedWindow))
            XCTAssertEqual(actual.minX, expected.minX, accuracy: 1.0, "reversal card=\(card)")
            XCTAssertEqual(actual.maxX, expected.maxX, accuracy: 1.0, "reversal card=\(card)")
            XCTAssertEqual(actual.minY, expected.minY, accuracy: 1.0, "reversal card=\(card)")
            XCTAssertEqual(actual.maxY, expected.maxY, accuracy: 1.0, "reversal card=\(card)")
        }
        session.end(token: token)
    }

    private final class TitleModel: ObservableObject {
        @Published var title = "A"
    }

    private struct LabelProbe: View {
        @ObservedObject var store: AppSettingsStore
        @ObservedObject var title: TitleModel

        var body: some View {
            WindowChipTitleLabel(title: title.title, color: .primary, scale: store.dockPanelHeight.scale,
                                 sizing: store.chipLabelSizing, chipID: "probe")
        }
    }

    func testNativeSliderMouseTrackingBracketsDragButNotTrackClick() {
        let panel = makePanel(size: NSSize(width: 320, height: 50))
        panel.alphaValue = 0
        let slider = WindowLabelWidthSliderView()
        slider.frame = NSRect(x: 10, y: 10, width: 300, height: 26)
        panel.contentView?.addSubview(slider)
        panel.orderFront(nil)
        panel.displayIfNeeded()
        defer { panel.orderOut(nil); panel.close() }
        var began = 0
        var ended: [UInt64?] = []
        var updates: [(WindowLabelWidth, UInt64?)] = []
        slider.beginEditing = { began += 1; return UInt64(began) }
        slider.endEditing = { ended.append($0) }
        slider.change = { updates.append(($0, $1)) }
        let cell = slider.cell as! NSSliderCell
        let knob = cell.knobRect(flipped: slider.isFlipped)
        XCTAssertGreaterThan(knob.width, 0)
        let start = slider.convert(CGPoint(x: knob.midX, y: knob.midY), to: nil)
        let finish = CGPoint(x: start.x + 50, y: start.y)
        func event(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
        }
        NSApp.postEvent(event(.leftMouseUp, finish), atStart: true)
        NSApp.postEvent(event(.leftMouseDragged, finish), atStart: true)
        slider.mouseDown(with: event(.leftMouseDown, start))
        XCTAssertEqual(began, 1)
        XCTAssertEqual(ended, [1])
        XCTAssertFalse(updates.isEmpty)
        XCTAssertTrue(updates.allSatisfy { $0.1 == 1 })

        updates = []
        let track = slider.convert(CGPoint(x: 30, y: knob.midY), to: nil)
        NSApp.postEvent(event(.leftMouseUp, track), atStart: true)
        slider.mouseDown(with: event(.leftMouseDown, track))
        XCTAssertEqual(began, 1)
        XCTAssertEqual(ended, [1])
        XCTAssertFalse(updates.isEmpty)
        XCTAssertTrue(updates.allSatisfy { $0.1 == nil })
    }

    func testNativeSliderCanReverseAtAnyFractionalWidth() {
        let slider = WindowLabelWidthSliderView()
        var widths: [CGFloat] = []
        slider.change = { width, _ in widths.append(FixedLabelLayout(width).card) }
        let cards: [CGFloat] = [84, 75.5, 62, 50, 40.25, 40, 40.5, 52.25, 83, 40, 82]
        for card in cards {
            slider.doubleValue = Double(card)
            XCTAssertTrue(slider.sendAction(slider.action, to: slider.target))
            XCTAssertEqual(slider.doubleValue, Double(card))
        }
        XCTAssertEqual(widths.count, cards.count)
        for (actual, expected) in zip(widths, cards) {
            XCTAssertEqual(actual, expected, accuracy: 0.00001)
        }
    }

    func testSixFixedLabelsMeasureTheWholeRowAcrossReversals() {
        let titles = ["窗口测试", "Wide World", "👩🏽‍💻 Demo", "", "e\u{301}", "A"]
        for height: CGFloat in [32, 40, 54, 120] {
            let scale = DockPanelHeight(clamping: height).scale
            func row(_ card: CGFloat) -> some View {
                let sizing = ChipLabelSizing(width: FixedLabelLayout.width(forCard: card), isFixed: true)
                return HStack(spacing: ChipPillMetrics.chipSpacing * scale) {
                    ForEach(titles, id: \.self) { title in
                        FixedWindowTitle(title: title, color: .primary, scale: scale,
                                         sizing: sizing, chipID: title)
                    }
                }
                .fixedSize()
                .transaction { $0.disablesAnimations = true }
            }
            let host = NSHostingView(rootView: row(131))
            for card: CGFloat in [131, 84, 78, 62, 54.25, 44.5, 40, 41, 63, 45, 40, 84] {
                host.rootView = row(card)
                host.layoutSubtreeIfNeeded()
                let expected = (6 * card + 5 * ChipPillMetrics.chipSpacing) * scale
                XCTAssertEqual(host.fittingSize.width, expected, accuracy: 1,
                               "height=\(height), card=\(card)")
            }
        }
    }

    func testLabelWidthCommitsMeasureTheActualLabelSynchronously() {
        let defaultsName = "label-layout-tests.\(UUID())"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let store = AppSettingsStore(defaults: defaults)
        store.setWindowLabelMode(.fixedWidth)
        let title = TitleModel()
        title.title = String(repeating: "long title ", count: 20)
        let presentation = PanelHeightResizePresentation()
        let panel = makePanel()
        let content = NSHostingView(rootView: LabelProbe(store: store, title: title)
            .modifier(PanelHeightResizeModifier(presentation: presentation)))
        let host = ManualPanelHost(contentView: content, in: panel)
        defer { panel.close() }
        host.layoutContent()
        let session = TaskbarLayoutSession()
        session.prepare = { presentation.kind = $0; host.layoutContent() }
        session.commit = {
            host.layoutContent()
            XCTAssertEqual(host.fittingSize.width,
                ChipPillMetrics.labelWidth(title: title.title, scale: store.dockPanelHeight.scale,
                                          sizing: store.chipLabelSizing), accuracy: 0.001)
        }
        session.release = { _ in presentation.kind = nil }
        store.layoutChangeHandler = { session.change($0, mutation: $1) }

        let token = session.begin(.labelWidth)
        for width: CGFloat in [30, 150, 80, 76, 75] {
            store.setWindowLabelWidth(WindowLabelWidth(clamping: width))
            XCTAssertEqual(host.fittingSize.width, width)
        }
        session.end(token: token)
        store.setWindowLabelWidth(WindowLabelWidth(clamping: 150))
        store.setWindowLabelWidth(WindowLabelWidth(clamping: 239))
        store.setWindowLabelMode(.fixedWidth)
        store.setWindowLabelWidth(.default)
        XCTAssertNil(session.active)
        XCTAssertFalse(presentation.isActive)
    }

    func testWidthChangeSettlesAnInFlightTitleAnimationEvenWhenItsTargetIsUnchanged() {
        let defaultsName = "label-animation-tests.\(UUID())"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let store = AppSettingsStore(defaults: defaults)
        let title = TitleModel()
        let presentation = PanelHeightResizePresentation()
        let panel = makePanel(size: NSSize(width: 400, height: 100))
        panel.alphaValue = 0
        var liveWidth: CGFloat = 0
        let content = NSHostingView(rootView: LabelProbe(store: store, title: title)
            .environment(\.labelBoxWidthTick, { _, width in liveWidth = width })
            .modifier(PanelHeightResizeModifier(presentation: presentation)))
        let host = ManualPanelHost(contentView: content, in: panel)
        panel.orderFront(nil)
        defer { panel.orderOut(nil); panel.close() }
        host.layoutContent()
        RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        let initialWidth = liveWidth
        title.title = String(repeating: "long title ", count: 20)
        host.layoutContent()
        RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        XCTAssertGreaterThan(liveWidth, initialWidth)
        XCTAssertLessThan(liveWidth, 140, "The probe must be sampling a moving label, not its terminal width")
        let session = TaskbarLayoutSession()
        session.prepare = { presentation.kind = $0; host.layoutContent() }
        session.commit = { host.layoutContent() }
        session.release = { _ in presentation.kind = nil }
        store.layoutChangeHandler = { session.change($0, mutation: $1) }
        store.setWindowLabelMode(.fixedWidth)
        XCTAssertEqual(liveWidth, 75)
        XCTAssertEqual(host.fittingSize.width, 75)
        for _ in 0..<4 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
            XCTAssertEqual(liveWidth, 75)
        }
    }

    func testLayoutSessionsAreExclusiveAndOldTokensCannotEndTheirSuccessor() {
        let session = TaskbarLayoutSession()
        var events: [String] = []
        session.prepare = { events.append("begin:\($0)") }
        session.commit = { events.append("commit") }
        session.release = { events.append("release:\($0)") }
        let width = session.begin(.labelWidth)
        let height = session.begin(.height)
        XCTAssertGreaterThan(height, width)
        XCTAssertFalse(session.accepts(width, kind: .labelWidth))
        XCTAssertTrue(session.accepts(height, kind: .height))
        XCTAssertEqual(events, ["begin:labelWidth", "commit", "release:labelWidth", "begin:height"])
        session.end(token: width)
        XCTAssertTrue(session.accepts(height, kind: .height))
        session.end(token: height)
        session.end(token: height)
        XCTAssertEqual(Array(events.suffix(2)), ["commit", "release:height"])
        XCTAssertEqual(events.count, 6)
        XCTAssertNil(session.active)
    }

    func testAllDisplayModesAndUnplugReleaseOnlyTheSelectedWakeInhibitorAfterFinalCommit() {
        let screens = [CGRect(x: 0, y: 0, width: 1000, height: 800),
                       CGRect(x: 1000, y: 0, width: 1000, height: 800)]
        let modes: [TaskbarScreenPlacement] = [.followMouse, .pinned(.init(uuid: "B", name: "B")),
                                             .allScreens, .allScreensPerDisplay]
        for mode in modes {
            let keys = TaskbarDisplaySet.desiredUnitKeys(placement: mode, connectedKeys: ["A", "B"])
            let frames: [CGRect?] = keys.map { $0 == "B" ? screens[1] : screens[0] }
            let wake = TaskbarLayoutSession.wakeUnitIndex(screenFrames: frames, settingsScreen: screens[1],
                                                         pointer: CGPoint(x: 10, y: 10))!
            XCTAssertEqual(wake, keys.count == 1 ? 0 : 1)
            XCTAssertEqual(TaskbarLayoutSession.wakeUnitIndex(screenFrames: frames, settingsScreen: nil,
                pointer: CGPoint(x: 10, y: 10)), 0)
            var visibility = keys.map { _ in PanelVisibilityState() }
            var finalCommit = false
            let session = TaskbarLayoutSession()
            session.prepare = { _ in visibility[wake].setInhibitor(.interactiveLabelWidth, active: true) }
            session.commit = {
                XCTAssertTrue(visibility[wake].autoHideInhibitors.contains(.interactiveLabelWidth))
                finalCommit = true
            }
            session.release = { _ in
                XCTAssertTrue(finalCommit)
                visibility[wake].setInhibitor(.interactiveLabelWidth, active: false)
            }
            for nextMode in modes {
                let token = session.begin(.labelWidth)
                XCTAssertEqual(visibility.filter { !$0.autoHideInhibitors.isEmpty }.count, 1)
                // Rebuild ends the session even when modes 3 and 4 have identical unit keys.
                session.end()
                _ = TaskbarDisplaySet.desiredUnitKeys(placement: nextMode, connectedKeys: ["A", "B"])
                XCTAssertTrue(visibility.allSatisfy { $0.autoHideInhibitors.isEmpty })
                XCTAssertFalse(session.accepts(token, kind: .labelWidth))
            }
            session.begin(.labelWidth)
            session.end()
            let unplugged = TaskbarDisplaySet.desiredUnitKeys(placement: mode, connectedKeys: ["A"])
            XCTAssertEqual(unplugged.count, 1)
            XCTAssertTrue(visibility.allSatisfy { $0.autoHideInhibitors.isEmpty })
            XCTAssertNil(session.active)
        }
        XCTAssertNil(TaskbarLayoutSession.wakeUnitIndex(screenFrames: [], settingsScreen: nil, pointer: .zero))
    }

    func testQueuedLayoutsAreDiscardedAcrossACompleteShortTransaction() async {
        let presentation = PanelHeightResizePresentation()
        let changes = PassthroughSubject<Bool, Never>()
        var delivered = 0
        let subscription = presentation.deferredChanges(from: changes).sink { _ in delivered += 1 }
        defer { subscription.cancel() }
        changes.send(true)
        presentation.kind = .labelWidth
        // The drag cancellation publishes a reopened slot while teardown is still on the stack.
        changes.send(false)
        presentation.invalidateQueuedLayouts()
        presentation.kind = nil
        await drainMainQueue()
        XCTAssertEqual(delivered, 0)
        changes.send(true)
        await drainMainQueue()
        XCTAssertEqual(delivered, 1)
    }

    func testWidthAndFixedPublishersFilterBeforeQueueingAndAtDelivery() async {
        let defaultsName = "label-publisher-tests.\(UUID())"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let store = AppSettingsStore(defaults: defaults)
        let presentation = PanelHeightResizePresentation()
        var delivered = 0
        let subscription = presentation.deferredChanges(from: Publishers.Merge3(
            store.$windowLabelWidth.removeDuplicates().dropFirst().map { _ in () },
            store.$automaticWindowLabelWidth.removeDuplicates().dropFirst().map { _ in () },
            store.$windowLabelMode.removeDuplicates().dropFirst().map { _ in () }
        )).sink { delivered += 1 }
        defer { subscription.cancel() }
        store.setWindowLabelWidth(WindowLabelWidth(clamping: 40))
        presentation.kind = .height
        presentation.kind = nil
        await drainMainQueue()
        XCTAssertEqual(delivered, 0)
        presentation.kind = .labelWidth
        store.setAutomaticWindowLabelWidth(AutomaticWindowLabelWidth(clamping: 190))
        store.setWindowLabelMode(.fixedWidth)
        presentation.kind = nil
        await drainMainQueue()
        XCTAssertEqual(delivered, 0)
        store.setWindowLabelMode(.automatic)
        await drainMainQueue()
        XCTAssertEqual(delivered, 1)
        store.setAutomaticWindowLabelWidth(AutomaticWindowLabelWidth(clamping: 95))
        await drainMainQueue()
        XCTAssertEqual(delivered, 2)
    }

    private final class ResizeModel: ObservableObject {
        @Published var height: CGFloat = 54
    }

    private final class HeightChangesModel: ObservableObject {
        @Published var height = DockPanelHeight.native
    }

    private struct ResizingProbe: View {
        @ObservedObject var model: ResizeModel

        var body: some View {
            HStack(spacing: 0) {
                Color.red.frame(width: model.height, height: model.height)
                Color.blue.frame(width: model.height * 3, height: model.height)
                    .animation(.linear(duration: 1), value: model.height)
            }
            .padding(20)
        }
    }

    private struct SizedProbeView: View {
        let size: CGSize

        var body: some View {
            Color.clear.frame(width: size.width, height: size.height)
        }
    }

    private final class FittingProbeView: NSView {
        var desiredSize = NSSize(width: 240, height: 80)

        override var fittingSize: NSSize { desiredSize }
        override var intrinsicContentSize: NSSize { desiredSize }
    }

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    func testHostedViewIsIsolatedFromPanelContentView() {
        let panel = makePanel()
        let content = NSView()

        let host = ManualPanelHost(contentView: content, in: panel)

        XCTAssertTrue(host.contentView === content)
        XCTAssertFalse(panel.contentView === content)
        XCTAssertEqual(panel.contentView?.subviews.count, 1)
        XCTAssertTrue(panel.contentView?.subviews.first === content)
    }

    func testHostedViewTracksPanelContentBounds() {
        let panel = makePanel(size: NSSize(width: 320, height: 100))
        let content = NSView()
        _ = ManualPanelHost(contentView: content, in: panel)

        XCTAssertEqual(content.frame, panel.contentView?.bounds)

        panel.setContentSize(NSSize(width: 640, height: 180))

        XCTAssertEqual(content.frame, panel.contentView?.bounds)
        XCTAssertEqual(content.frame.size, NSSize(width: 640, height: 180))
    }

    func testFittingSizeIsDelegatedToHostedView() {
        let panel = makePanel()
        let content = FittingProbeView()
        let host = ManualPanelHost(contentView: content, in: panel)

        XCTAssertEqual(host.fittingSize, NSSize(width: 240, height: 80))

        content.desiredSize = NSSize(width: 420, height: 160)

        XCTAssertEqual(host.fittingSize, NSSize(width: 420, height: 160))
    }

    func testHostedDesiredSizeChangeDoesNotResizePanel() {
        let panel = makePanel(size: NSSize(width: 500, height: 120))
        let content = FittingProbeView()
        _ = ManualPanelHost(contentView: content, in: panel)
        let originalFrame = panel.frame

        content.desiredSize = NSSize(width: 900, height: 400)
        content.invalidateIntrinsicContentSize()
        content.needsLayout = true
        panel.layoutIfNeeded()

        XCTAssertEqual(panel.frame, originalFrame)
    }

    func testHostingViewSizeChangeDoesNotResizeVisiblePanel() {
        let panel = makePanel(size: NSSize(width: 500, height: 120))
        panel.alphaValue = 0
        let content = NSHostingView(rootView: SizedProbeView(size: CGSize(width: 240, height: 80)))
        _ = ManualPanelHost(contentView: content, in: panel)
        panel.orderFront(nil)
        defer { panel.orderOut(nil); panel.close() }
        panel.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        let originalFrame = panel.frame

        content.rootView = SizedProbeView(size: CGSize(width: 900, height: 400))
        content.invalidateIntrinsicContentSize()
        content.needsLayout = true
        panel.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))

        XCTAssertEqual(panel.frame, originalFrame)
    }

    func testZeroSizedPanelStillMeasuresHostingContent() {
        let panel = makePanel(size: .zero)
        let content = NSHostingView(rootView: SizedProbeView(size: CGSize(width: 380, height: 36)))
        let host = ManualPanelHost(contentView: content, in: panel)

        panel.layoutIfNeeded()

        XCTAssertEqual(host.fittingSize, NSSize(width: 380, height: 36))
        XCTAssertEqual(panel.frame.size, .zero)
    }

    func testReplacingPanelContentDetachesHostedViewFromWindow() {
        let panel = makePanel()
        let content = NSView()
        let host = ManualPanelHost(contentView: content, in: panel)
        XCTAssertTrue(content.window === panel)

        panel.contentView = NSView()

        XCTAssertNil(content.window)
        XCTAssertFalse(panel.contentView === content)
        XCTAssertTrue(host.contentView === content)
    }

    func testInteractiveResizeMeasuresPublishedSizeWithoutWaitingForRunLoop() {
        let panel = makePanel(size: NSSize(width: 256, height: 94))
        let model = ResizeModel()
        let presentation = PanelHeightResizePresentation()
        presentation.isActive = true
        let content = NSHostingView(rootView: ResizingProbe(model: model)
            .modifier(PanelHeightResizeModifier(presentation: presentation)))
        let host = ManualPanelHost(contentView: content, in: panel)
        host.layoutContent()

        // Reverse direction repeatedly: neither a stale fitting size nor a label-width
        // animation may put the next panel frame on a different scale from its content.
        for height: CGFloat in [55, 70, 32, 120, 40, 80, 54] {
            model.height = height
            host.layoutContent()
            let expected = NSSize(width: height * 4 + 40, height: height + 40)
            XCTAssertEqual(host.fittingSize, expected)
            panel.setFrame(NSRect(origin: .zero, size: expected), display: false)
            panel.layoutIfNeeded()
            host.layoutContent()
            XCTAssertEqual(content.frame.size, expected)
            XCTAssertEqual(host.fittingSize, expected)
        }
    }

    func testInteractiveHeightChangesAreNotReplayedAfterTheSessionEnds() async {
        let model = HeightChangesModel()
        let presentation = PanelHeightResizePresentation()
        var delivered: [DockPanelHeight] = []
        let subscription = presentation.nonInteractiveHeightChanges(from: model.$height)
            .sink { delivered.append($0) }
        defer { subscription.cancel() }

        presentation.isActive = true
        model.height = DockPanelHeight(clamping: 32)
        model.height = DockPanelHeight(clamping: 120)
        presentation.isActive = false
        await drainMainQueue()
        XCTAssertTrue(delivered.isEmpty)

        model.height = .native
        await drainMainQueue()
        XCTAssertEqual(delivered, [.native])
    }

    func testQueuedOrdinaryHeightChangeStandsDownWhenADragStarts() async {
        let model = HeightChangesModel()
        let presentation = PanelHeightResizePresentation()
        var delivered: [DockPanelHeight] = []
        let subscription = presentation.nonInteractiveHeightChanges(from: model.$height)
            .sink { delivered.append($0) }
        defer { subscription.cancel() }

        model.height = DockPanelHeight(clamping: 80)
        presentation.isActive = true
        await drainMainQueue()
        XCTAssertTrue(delivered.isEmpty)

        presentation.isActive = false
        await drainMainQueue()
        XCTAssertTrue(delivered.isEmpty)
    }

    func testOrdinaryHeightChangesArriveAfterAssignmentWithoutAnInitialLayout() async {
        let model = HeightChangesModel()
        let presentation = PanelHeightResizePresentation()
        var delivered: [DockPanelHeight] = []
        let subscription = presentation.nonInteractiveHeightChanges(from: model.$height)
            .sink { height in
                XCTAssertEqual(model.height, height)
                delivered.append(height)
            }
        defer { subscription.cancel() }

        await drainMainQueue()
        XCTAssertTrue(delivered.isEmpty)
        let height = DockPanelHeight(clamping: 80)
        model.height = height
        model.height = height
        XCTAssertTrue(delivered.isEmpty)
        await drainMainQueue()
        XCTAssertEqual(delivered, [height])
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func makePanel(size: NSSize = NSSize(width: 400, height: 100)) -> NonConstrainingPanel {
        NonConstrainingPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
    }
}
