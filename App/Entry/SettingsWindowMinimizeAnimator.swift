import AppKit
import CoreGraphics
import QuartzCore

/// Dedicated `NSWindow` subclass for Tungsten Edge's Settings window.
///
/// Routes every minimize trigger (yellow traffic-light button, `⌘M`, AX minimize, or programmatic
/// `miniaturize`) into the controller's self-managed transition so the window never falls back to
/// macOS's native Dock minimize.
@MainActor
final class SettingsWindow: NSWindow {
    var onRequestMinimize: (() -> Void)?
    var canPerformMinimize: (() -> Bool)?

    override func performMiniaturize(_ sender: Any?) {
        onRequestMinimize?()
    }

    override func miniaturize(_ sender: Any?) {
        onRequestMinimize?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Dispatch to the view hierarchy first so `HotKeyRecorderNSView` can still record `⌘M`.
        if super.performKeyEquivalent(with: event) {
            return true
        }
        guard event.type == .keyDown,
              SelfSettingsWindow.isMinimizeKeyEquivalent(
                  charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                  modifierFlags: event.modifierFlags
              ) else {
            return false
        }
        onRequestMinimize?()
        return true
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(performMiniaturize(_:))
            || item.action == #selector(miniaturize(_:)) {
            return canPerformMinimize?() ?? false
        }
        return super.validateUserInterfaceItem(item)
    }
}

/// Renders the Settings window's minimize/restore transition as a snapshot `CALayer` inside
/// per-screen non-activating overlay panels pinned into the taskbar's `OverlaySpaceHost`.
@MainActor
final class SettingsWindowMinimizeAnimator {
    struct WindowSnapshot {
        let image: CGImage
        let size: CGSize
        let scale: CGFloat
        let cornerRadius: CGFloat
    }

    private struct OverlaySurface {
        let panel: NonConstrainingPanel
        let screenFrame: CGRect
        var panelFrame: CGRect
        let rootLayer: CALayer
        let shadowLayer: CALayer
        let imageLayer: CALayer
    }

    var pinOverlayWindows: (([Int]) -> Void)?

    private var surfaces: [OverlaySurface] = []
    private var activeFlight: SelfSettingsWindow.MinimizeFlight?
    private var flightBeginTime: CFTimeInterval = 0
    private var startSignal: AnimationStartSignal?
    private var finishTimer: Timer?
    private var pendingCompletion: (() -> Void)?
    private var generation: UInt64 = 0
    /// Fallback margin beyond `flight.duration` in case Core Animation drops a completion block.
    private static let fallbackCompletionMargin: TimeInterval = 0.12
    /// Brief cross-dissolve duration once the real window is ordered in beneath the stationary
    /// overlay (with overlay shadow turned off in the same commit to prevent double-shadow flash).
    private static let restoreCrossDissolveDuration: TimeInterval = 0.045
    private static let overlayShadowOpacity: Float = 0.38

    var isAnimating: Bool { activeFlight != nil }

    deinit {
        finishTimer?.invalidate()
    }

    /// Captures the full Settings window (including titlebar, toolbar, and SwiftUI content) in
    /// process via `NSThemeFrame.cacheDisplay` — no Screen Recording permission required.
    func captureSnapshot(of window: NSWindow) -> WindowSnapshot? {
        guard let frameView = window.contentView?.superview else { return nil }
        let size = frameView.bounds.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = max(1, window.backingScaleFactor)
        let pixelsWide = Int((size.width * scale).rounded())
        let pixelsHigh = Int((size.height * scale).rounded())
        guard pixelsWide > 0, pixelsHigh > 0 else { return nil }

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelsWide,
            pixelsHigh: pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = size
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        guard let drawn = rep.cgImage, let detached = Self.detachedImage(drawn) else {
            return nil
        }

        let fallbackRadius: CGFloat
        if #available(macOS 26, *) {
            fallbackRadius = 16
        } else {
            fallbackRadius = 10
        }
        let measuredRadius = frameView.layer?.cornerRadius ?? 0
        let cornerRadius = measuredRadius > 0 ? measuredRadius : fallbackRadius
        return WindowSnapshot(
            image: detached,
            size: size,
            scale: scale,
            cornerRadius: cornerRadius
        )
    }

    /// Evaluates the exact analytical pose at `now` so a mid-flight interruption reverses smoothly
    /// without reading stale `CALayer.presentation()` coordinates.
    func currentPose(at now: CFTimeInterval = CACurrentMediaTime()) -> SelfSettingsWindow.MinimizePose? {
        guard let activeFlight else { return nil }
        return activeFlight.pose(atElapsed: max(0, now - flightBeginTime))
    }

    func start(
        snapshot: WindowSnapshot,
        flight: SelfSettingsWindow.MinimizeFlight,
        onOverlayReady: (() -> Void)? = nil,
        onComplete: @escaping () -> Void
    ) {
        generation &+= 1
        let expectedGeneration = generation
        finishTimer?.invalidate()
        finishTimer = nil
        startSignal = nil
        pendingCompletion = nil

        let surfaceTargets = surfaceTargetsForFlight(snapshotSize: snapshot.size, flight: flight)
        guard !surfaceTargets.isEmpty else {
            onOverlayReady?()
            activeFlight = nil
            onComplete()
            return
        }

        reconcileSurfaces(for: surfaceTargets)
        let bounds = CGRect(origin: .zero, size: snapshot.size)
        let shadowPath = CGPath(
            roundedRect: bounds,
            cornerWidth: snapshot.cornerRadius,
            cornerHeight: snapshot.cornerRadius,
            transform: nil
        )

        // Commit the start pose and order overlay front before hiding the real window on minimize.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for surface in surfaces {
            surface.rootLayer.frame = CGRect(origin: .zero, size: surface.panelFrame.size)
            surface.shadowLayer.removeAllAnimations()
            surface.imageLayer.removeAllAnimations()
            surface.shadowLayer.bounds = bounds
            surface.shadowLayer.shadowPath = shadowPath
            surface.shadowLayer.shadowOpacity = Self.overlayShadowOpacity
            surface.imageLayer.frame = bounds
            surface.imageLayer.contents = snapshot.image
            surface.imageLayer.contentsScale = snapshot.scale
            surface.imageLayer.cornerRadius = snapshot.cornerRadius
            surface.imageLayer.opacity = 1
            surface.shadowLayer.position = Self.localPoint(
                flight.startPose.center,
                in: surface.panelFrame
            )
            surface.shadowLayer.transform = CATransform3DMakeScale(
                flight.startPose.scale,
                flight.startPose.scale,
                1
            )
            surface.shadowLayer.opacity = Float(flight.startPose.opacity)
        }
        CATransaction.commit()

        for surface in surfaces {
            surface.panel.orderFrontRegardless()
        }
        pinOverlayWindows?(surfaces.map { $0.panel.windowNumber })

        if let onOverlayReady {
            CATransaction.flush()
            onOverlayReady()
        }

        let curve = flight.curve
        let timing = CAMediaTimingFunction(
            controlPoints: Float(curve.c1x),
            Float(curve.c1y),
            Float(curve.c2x),
            Float(curve.c2y)
        )
        let opacityValues = flight.opacityKeyframes.values.map { NSNumber(value: Double($0)) }
        let opacityKeyTimes = flight.opacityKeyframes.keyTimes.map { NSNumber(value: Double($0)) }

        activeFlight = flight
        flightBeginTime = CACurrentMediaTime()
        pendingCompletion = onComplete
        let signal = AnimationStartSignal { [weak self] in
            guard let self, self.generation == expectedGeneration else { return }
            self.flightBeginTime = CACurrentMediaTime()
        }
        startSignal = signal

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                self?.completeFlightIfCurrent(generation: expectedGeneration)
            }
        }
        for (index, surface) in surfaces.enumerated() {
            let startPos = Self.localPoint(flight.startPose.center, in: surface.panelFrame)
            let endPos = Self.localPoint(flight.endPose.center, in: surface.panelFrame)

            let positionAnim = CABasicAnimation(keyPath: "position")
            positionAnim.fromValue = NSValue(point: startPos)
            positionAnim.toValue = NSValue(point: endPos)
            positionAnim.duration = flight.duration
            positionAnim.timingFunction = timing
            positionAnim.fillMode = .backwards
            if index == 0 {
                positionAnim.delegate = signal
            }

            let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
            scaleAnim.fromValue = NSNumber(value: Double(flight.startPose.scale))
            scaleAnim.toValue = NSNumber(value: Double(flight.endPose.scale))
            scaleAnim.duration = flight.duration
            scaleAnim.timingFunction = timing
            scaleAnim.fillMode = .backwards

            let opacityAnim = CAKeyframeAnimation(keyPath: "opacity")
            opacityAnim.values = opacityValues
            opacityAnim.keyTimes = opacityKeyTimes
            opacityAnim.calculationMode = .linear
            opacityAnim.duration = flight.duration
            opacityAnim.fillMode = .backwards

            surface.shadowLayer.position = endPos
            surface.shadowLayer.transform = CATransform3DMakeScale(
                flight.endPose.scale,
                flight.endPose.scale,
                1
            )
            surface.shadowLayer.opacity = Float(flight.endPose.opacity)

            surface.shadowLayer.add(positionAnim, forKey: "settingsMinimize.position")
            surface.shadowLayer.add(scaleAnim, forKey: "settingsMinimize.scale")
            surface.shadowLayer.add(opacityAnim, forKey: "settingsMinimize.opacity")
        }
        CATransaction.commit()

        // Safety fallback only: real completion is driven by `CATransaction.setCompletionBlock`
        // so handoff never fires ahead of Core Animation's final rendered frame.
        let timer = Timer(
            timeInterval: flight.duration + Self.fallbackCompletionMargin,
            repeats: false
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.completeFlightIfCurrent(generation: expectedGeneration)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        finishTimer = timer
    }

    private func completeFlightIfCurrent(generation expectedGeneration: UInt64) {
        guard generation == expectedGeneration, let completion = pendingCompletion else { return }
        finishTimer?.invalidate()
        finishTimer = nil
        startSignal = nil
        activeFlight = nil
        pendingCompletion = nil
        completion()
    }

    /// Tears down overlay panels immediately (on minimize end) or drops the overlay shadow in the
    /// same commit as the real window reveal and cross-dissolves the image layer away (on restore
    /// end) so there is never a double-shadow pulse or 1-frame toolbar bezel snap.
    func dismissOverlay(afterOneFrame: Bool, then afterDismiss: (() -> Void)? = nil) {
        finishTimer?.invalidate()
        finishTimer = nil
        startSignal = nil
        pendingCompletion = nil
        activeFlight = nil
        guard !surfaces.isEmpty else {
            afterDismiss?()
            return
        }
        if !afterOneFrame {
            closeAllSurfaces()
            afterDismiss?()
            return
        }
        let expectedGeneration = generation
        let fadeDuration = Self.restoreCrossDissolveDuration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for surface in surfaces {
            // The real window underneath now casts the native shadow; drop ours in the same commit.
            surface.shadowLayer.shadowOpacity = 0
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = NSNumber(value: 1.0)
            fade.toValue = NSNumber(value: 0.0)
            fade.duration = fadeDuration
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            fade.fillMode = .backwards
            surface.imageLayer.opacity = 0
            surface.imageLayer.add(fade, forKey: "settingsMinimize.handoffFade")
        }
        CATransaction.commit()
        CATransaction.flush()

        DispatchQueue.main.asyncAfter(deadline: .now() + fadeDuration + 0.01) { [weak self] in
            guard let self, self.generation == expectedGeneration else { return }
            self.closeAllSurfaces()
            afterDismiss?()
        }
    }

    /// Cancels any active flight and immediately closes all overlay panels.
    func cancel() {
        generation &+= 1
        finishTimer?.invalidate()
        finishTimer = nil
        startSignal = nil
        pendingCompletion = nil
        activeFlight = nil
        closeAllSurfaces()
    }

    // MARK: - Private

    private struct SurfaceTarget {
        let screenFrame: CGRect
        let panelFrame: CGRect
    }

    private func surfaceTargetsForFlight(
        snapshotSize: CGSize,
        flight: SelfSettingsWindow.MinimizeFlight
    ) -> [SurfaceTarget] {
        let allScreens = NSScreen.screens
        guard !allScreens.isEmpty else { return [] }
        return allScreens.compactMap { screen in
            guard let panelFrame = SelfSettingsWindow.overlayPanelFrame(
                snapshotSize: snapshotSize,
                flight: flight,
                screenFrame: screen.frame
            ) else { return nil }
            return SurfaceTarget(screenFrame: screen.frame, panelFrame: panelFrame)
        }
    }

    private func reconcileSurfaces(for targets: [SurfaceTarget]) {
        var kept: [OverlaySurface] = []
        for var existing in surfaces {
            if let match = targets.first(where: { $0.screenFrame == existing.screenFrame }) {
                if !existing.panelFrame.contains(match.panelFrame) {
                    existing.panel.setFrame(match.panelFrame, display: false)
                    existing.panelFrame = match.panelFrame
                }
                kept.append(existing)
            } else {
                existing.panel.orderOut(nil)
                existing.panel.close()
            }
        }
        for target in targets where !kept.contains(where: { $0.screenFrame == target.screenFrame }) {
            kept.append(makeSurface(screenFrame: target.screenFrame, panelFrame: target.panelFrame))
        }
        surfaces = kept
    }

    private func makeSurface(screenFrame: CGRect, panelFrame: CGRect) -> OverlaySurface {
        let panel = NonConstrainingPanel(
            contentRect: panelFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = PanelCollectionBehavior.standard
        panel.isFloatingPanel = true
        // `isFloatingPanel = true` resets `level`, so set the carrier level after it.
        panel.level = PanelLevel.carrier

        let rootView = NSView(frame: CGRect(origin: .zero, size: panelFrame.size))
        let rootLayer = CALayer()
        rootLayer.frame = rootView.bounds
        rootLayer.masksToBounds = true
        // Layer-hosting view: assign `layer` before `wantsLayer = true`.
        rootView.layer = rootLayer
        rootView.wantsLayer = true
        rootView.layerContentsRedrawPolicy = .never
        panel.contentView = rootView

        let shadowLayer = CALayer()
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = Self.overlayShadowOpacity
        shadowLayer.shadowRadius = 26
        shadowLayer.shadowOffset = CGSize(width: 0, height: -14)

        let imageLayer = CALayer()
        imageLayer.contentsGravity = .resize
        imageLayer.cornerCurve = .continuous
        imageLayer.masksToBounds = true
        imageLayer.borderWidth = 0.5
        imageLayer.borderColor = NSColor.black.withAlphaComponent(0.10).cgColor

        shadowLayer.addSublayer(imageLayer)
        rootLayer.addSublayer(shadowLayer)

        return OverlaySurface(
            panel: panel,
            screenFrame: screenFrame,
            panelFrame: panelFrame,
            rootLayer: rootLayer,
            shadowLayer: shadowLayer,
            imageLayer: imageLayer
        )
    }

    private func closeAllSurfaces() {
        for surface in surfaces {
            surface.shadowLayer.removeAllAnimations()
            surface.panel.orderOut(nil)
            surface.panel.close()
        }
        surfaces.removeAll()
    }

    private static func localPoint(_ screenPoint: CGPoint, in panelFrame: CGRect) -> CGPoint {
        CGPoint(x: screenPoint.x - panelFrame.minX, y: screenPoint.y - panelFrame.minY)
    }

    /// Copies `NSBitmapImageRep.cgImage` into an owned buffer so the image outlives the rep.
    private static func detachedImage(_ image: CGImage) -> CGImage? {
        guard let context = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }
}
