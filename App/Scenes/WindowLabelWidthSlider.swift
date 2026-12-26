import AppKit
import SwiftUI

struct WindowLabelWidthSlider: NSViewRepresentable {
    enum Mode: Equatable {
        case fixed(WindowLabelWidth)
        case automatic(AutomaticWindowLabelWidth)
    }

    let mode: Mode
    let coordinator: SettingsCoordinator

    func makeNSView(context: Context) -> WindowLabelWidthSliderView {
        let slider = WindowLabelWidthSliderView()
        slider.beginEditing = { coordinator.beginWindowLabelWidthEditing() }
        slider.endEditing = { coordinator.endWindowLabelWidthEditing(token: $0) }
        slider.change = { coordinator.setWindowLabelWidth($0, token: $1) }
        slider.automaticChange = { coordinator.setAutomaticWindowLabelWidth($0, token: $1) }
        slider.sync(mode: mode)
        return slider
    }

    func updateNSView(_ slider: WindowLabelWidthSliderView, context: Context) {
        slider.sync(mode: mode)
    }

    static func dismantleNSView(_ slider: WindowLabelWidthSliderView, coordinator: ()) {
        slider.finishEditing()
        slider.beginEditing = nil
        slider.endEditing = nil
        slider.change = nil
        slider.automaticChange = nil
    }
}

final class WindowLabelWidthSliderView: NSSlider {
    private enum TrackKind: Equatable { case fixed, automatic }

    var beginEditing: (() -> UInt64?)?
    var endEditing: ((UInt64?) -> Void)?
    var change: ((WindowLabelWidth, UInt64?) -> Void)?
    var automaticChange: ((AutomaticWindowLabelWidth, UInt64?) -> Void)?
    private let sliderCell = WindowLabelWidthSliderCell()
    private var trackKind: TrackKind = .fixed
    private var sessionToken: UInt64?
    private var trackingMouse = false

    init() {
        super.init(frame: .zero)
        cell = sliderCell
        applyTrackKind(.fixed)
        doubleValue = Double(FixedLabelLayout(.default).card)
        isContinuous = true
        target = self
        action = #selector(valueChanged)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func sync(mode: WindowLabelWidthSlider.Mode) {
        switch mode {
        case let .fixed(width):
            sync(width: width)
        case let .automatic(width):
            sync(automaticWidth: width)
        }
    }

    func sync(width: WindowLabelWidth) {
        guard !trackingMouse else { return }
        if trackKind != .fixed {
            finishEditing()
            applyTrackKind(.fixed)
        }
        doubleValue = Double(FixedLabelLayout(width).card)
    }

    func sync(automaticWidth: AutomaticWindowLabelWidth) {
        guard !trackingMouse else { return }
        if trackKind != .automatic {
            finishEditing()
            applyTrackKind(.automatic)
        }
        doubleValue = Double(automaticWidth.points)
    }

    private func applyTrackKind(_ kind: TrackKind) {
        trackKind = kind
        switch kind {
        case .fixed:
            minValue = Double(FixedLabelLayout.minimum)
            maxValue = Double(FixedLabelLayout.maximum)
            sliderCell.defaultFraction = (FixedLabelLayout(.default).card - FixedLabelLayout.minimum)
                / (FixedLabelLayout.maximum - FixedLabelLayout.minimum)
            setAccessibilityLabel(String(localized: "Window label width"))
        case .automatic:
            minValue = Double(AutomaticWindowLabelWidth.minimum)
            maxValue = Double(AutomaticWindowLabelWidth.maximum)
            sliderCell.defaultFraction = (AutomaticWindowLabelWidth.default.points - AutomaticWindowLabelWidth.minimum)
                / (AutomaticWindowLabelWidth.maximum - AutomaticWindowLabelWidth.minimum)
            setAccessibilityLabel(String(localized: "Maximum window label width"))
        }
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        trackingMouse = true
        let point = convert(event.locationInWindow, from: nil)
        if let cell = cell as? NSSliderCell, cell.knobRect(flipped: isFlipped).contains(point) {
            sessionToken = beginEditing?()
        }
        defer { trackingMouse = false; finishEditing() }
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let delta: Int
        switch event.keyCode {
        case 123, 125: delta = -1
        case 124, 126: delta = 1
        default: super.keyDown(with: event); return
        }
        doubleValue = min(max(doubleValue + Double(delta), minValue), maxValue)
        emitChange(token: nil)
    }

    @objc private func valueChanged() {
        // A track click is a short commit; a subsequent drag holds a session until mouse-up.
        if trackingMouse, sessionToken == nil, NSApp.currentEvent?.type == .leftMouseDragged {
            sessionToken = beginEditing?()
        }
        emitChange(token: sessionToken)
    }

    private func emitChange(token: UInt64?) {
        switch trackKind {
        case .fixed:
            change?(FixedLabelLayout.width(forCard: CGFloat(doubleValue)), token)
        case .automatic:
            automaticChange?(AutomaticWindowLabelWidth(clamping: CGFloat(doubleValue)), token)
        }
    }

    func finishEditing() {
        if let token = sessionToken { endEditing?(token) }
        sessionToken = nil
    }
}

private final class WindowLabelWidthSliderCell: NSSliderCell {
    var defaultFraction: CGFloat = (FixedLabelLayout(.default).card - FixedLabelLayout.minimum)
        / (FixedLabelLayout.maximum - FixedLabelLayout.minimum)

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        super.drawBar(inside: rect, flipped: flipped)
        let x = rect.minX + rect.width * defaultFraction
        let marker = NSBezierPath()
        marker.move(to: NSPoint(x: x, y: flipped ? rect.maxY + 1 : rect.minY - 1))
        marker.line(to: NSPoint(x: x, y: flipped ? rect.maxY + 5 : rect.minY - 5))
        marker.lineWidth = 1
        NSColor.secondaryLabelColor.setStroke()
        marker.stroke()
    }
}
