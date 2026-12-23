import SwiftUI

/// Where the capsule rests (`page`) and how far a live trackpad gesture has pulled it (`drag`).
/// The page is not clamped here — the member list changes underneath it — the view clamps on read.
@MainActor
final class DrawerCapsulePager: ObservableObject {
    @Published private(set) var page = 0
    @Published private(set) var drag: CGFloat = 0
    /// True from the moment a turn is committed until its spring has visibly settled. App cells
    /// ignore clicks meanwhile: the click page has already moved on while the old icons are
    /// still the larger ones on screen.
    @Published private(set) var isTurning = false
    /// Any paging motion, including releases that end on the page already hit (`isTurning` stays
    /// false there while the spring still moves the icons). Gates drag pickup only.
    @Published private(set) var motionInProgress = false
    @Published private(set) var reflowFrom: [String: DrawerCapsulePaging.IconPose] = [:]
    @Published private(set) var reflowProgress: CGFloat = 1
    private var turnTimer: Timer?
    private var motionTimer: Timer?
    private var reflowTimer: Timer?
    private var returnTimer: Timer?
    private var motionGeneration = 0
    private var returnGeneration = 0
    private var reflowGeneration = 0

    var isResting: Bool { !motionInProgress && reflowFrom.isEmpty }
    var returnPaused = false {
        didSet {
            if returnPaused { cancelReturn() }
            else if pointerAway { scheduleReturn() }
        }
    }
    /// Whether the pointer is off the capsule. Kept here, not only reacted to, because a turn can
    /// settle after the pointer has already left — the return must be armed at that point too.
    var pointerAway = true {
        didSet {
            guard pointerAway != oldValue else { return }
            if pointerAway { scheduleReturn() } else { cancelReturn() }
        }
    }

    /// Turn springs are critically damped: any overshoot past a page plays the start of the next
    /// turn, which reads as the capsule moving again just after it landed. A wheel notch plays the
    /// whole handover on its own; a trackpad release has the fingers' travel behind it.
    private static let wheelTurn = Animation.spring(response: 0.38, dampingFraction: 1)
    private static let releaseTurn = Animation.spring(response: 0.32, dampingFraction: 1)
    private static let returnHome = Animation.spring(response: 0.5, dampingFraction: 0.9)
    private static let returnDelay: TimeInterval = 3
    /// By now the arriving icons are within about a point of rest for the turn springs, and the
    /// apps they replace have shrunk to nothing.
    private static let turnSettle: TimeInterval = 0.3
    /// Within a tenth of a point of rest, so the carrier lifts off exactly where the icon is.
    private static let turnRest: TimeInterval = 0.5
    private static let returnHomeRest: TimeInterval = 0.8

    deinit {
        returnTimer?.invalidate()
        turnTimer?.invalidate()
        motionTimer?.invalidate()
        reflowTimer?.invalidate()
    }

    /// Commits a turn to `target`; gates app clicks only when the page really changes.
    private func turn(to target: Int, from shown: Int, animation: Animation, rest: TimeInterval) {
        if target != shown {
            isTurning = true
            turnTimer?.invalidate()
            let timer = Timer(timeInterval: Self.turnSettle, repeats: false) { [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    self?.turnTimer = nil
                    self?.isTurning = false
                }
            }
            turnTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        if motionInProgress || target != page || drag != 0 {
            motionGeneration &+= 1
            let generation = motionGeneration
            motionInProgress = true
            motionTimer?.invalidate()
            let timer = Timer(timeInterval: rest, repeats: false) { [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.motionGeneration == generation else { return }
                    self.motionInProgress = false
                    self.motionTimer = nil
                }
            }
            motionTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        withAnimation(animation) {
            page = target
            drag = 0
        }
    }

    /// A wheel notch: one page, animated.
    func step(_ direction: Int, pageCount: Int) {
        let shown = DrawerCapsulePaging.clampedPage(page, pageCount: pageCount)
        turn(to: DrawerCapsulePaging.clampedPage(shown + direction, pageCount: pageCount),
             from: shown, animation: Self.wheelTurn, rest: Self.turnRest)
        if pointerAway { scheduleReturn() }
    }

    /// Trackpad travel follows the fingers frame by frame, so it is never animated.
    func drag(points: CGFloat, side: CGFloat) {
        guard side > 0, points.isFinite else { return }
        motionGeneration &+= 1
        motionTimer?.invalidate()
        motionInProgress = true
        cancelReturn()
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { drag = min(max(drag - points / side, -1), 1) }
    }

    func endDrag(pageCount: Int) {
        // The click page before release is the one nearest to what is shown; only a release that
        // lands elsewhere changes what a click would hit.
        let shown = DrawerCapsulePaging.hitPage(page: page, drag: drag, pageCount: pageCount)
        turn(to: DrawerCapsulePaging.settledPage(page: page, drag: drag, pageCount: pageCount),
             from: shown, animation: Self.releaseTurn, rest: Self.turnRest)
        if pointerAway { scheduleReturn() }
    }

    /// Back to the first page at once (paging was switched off).
    func showFirstPage(pageCount: Int) {
        cancelReturn()
        turn(to: 0, from: DrawerCapsulePaging.hitPage(page: page, drag: drag, pageCount: pageCount),
             animation: Self.returnHome, rest: Self.returnHomeRest)
    }

    /// The icons glide from the poses `visible` had to their new ones. Poses, never indices: an
    /// index swept from 0 to 2 would pass through the cell in between.
    func reflow(from visible: [String]) {
        reflowGeneration &+= 1
        let generation = reflowGeneration
        reflowTimer?.invalidate()
        let shown = DrawerCapsulePaging.clampedPage(page, pageCount: DrawerCapsulePaging.pageCount(memberCount: visible.count))
        reflowFrom = Dictionary(uniqueKeysWithValues: visible.enumerated().map {
            ($0.element, DrawerCapsulePaging.restPose(slot: $0.offset - shown * 3))
        })
        reflowProgress = 0
        DispatchQueue.main.async { [weak self] in
            guard let self, self.reflowGeneration == generation else { return }
            withAnimation(.timingCurve(0.25, 0.46, 0.45, 0.94, duration: 0.32)) {
                self.reflowProgress = 1
            }
        }
        let timer = Timer(timeInterval: 0.35, repeats: false) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.reflowGeneration == generation else { return }
                self.finishReflow()
            }
        }
        reflowTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func finishReflow() {
        guard !reflowFrom.isEmpty else { return }
        reflowGeneration &+= 1
        reflowTimer?.invalidate()
        reflowTimer = nil
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            reflowFrom = [:]
            reflowProgress = 1
        }
    }

    private func scheduleReturn() {
        cancelReturn()
        guard page != 0, !returnPaused else { return }
        let generation = returnGeneration
        let timer = Timer(timeInterval: Self.returnDelay, repeats: false) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.returnGeneration == generation, !self.returnPaused,
                      self.pointerAway else { return }
                self.returnTimer = nil
                self.turn(to: 0, from: self.page, animation: Self.returnHome, rest: Self.returnHomeRest)
            }
        }
        returnTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func cancelReturn() {
        returnGeneration &+= 1
        returnTimer?.invalidate()
        returnTimer = nil
    }
}
