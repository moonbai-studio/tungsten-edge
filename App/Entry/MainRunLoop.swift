import Foundation

enum MainRunLoop {
    // A nested event loop inside a main-queue block cannot service further main-queue work.
    static func perform(_ body: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated { body() }
        }
    }

    static func run<T: Sendable>(_ body: @escaping @MainActor () -> T) async -> T {
        await withCheckedContinuation { continuation in
            perform { continuation.resume(returning: body()) }
        }
    }
}

/// Defers modal alerts (such as Sparkle's `NSAlert.runModal`) out of main-queue dispatch blocks
/// and menu-tracking loops (`NSEventTrackingRunLoopMode`) onto a `.default`-mode run-loop turn,
/// activates the `.accessory` app right before presentation, and drops stale queued alerts (and
/// late acknowledgements) if the owning session is dismissed before they complete.
@MainActor
final class ModalAlertPresentationScheduler {
    typealias Schedule = (@escaping @MainActor () -> Void) -> Void

    private let schedule: Schedule
    private let activate: @MainActor () -> Void
    private var generation: UInt64 = 0

    init(
        schedule: @escaping Schedule = MainRunLoop.perform,
        activate: @escaping @MainActor () -> Void
    ) {
        self.schedule = schedule
        self.activate = activate
    }

    func present(_ body: @escaping @MainActor () -> Void) {
        let token = generation
        schedule { [weak self] in
            guard let self, self.generation == token else { return }
            self.activate()
            body()
        }
    }

    /// Wraps an acknowledgement closure with the current generation so a late dismissal from an
    /// already-aborted session cannot tear down a newer update session.
    func guarded(_ acknowledgement: @escaping () -> Void) -> () -> Void {
        let token = generation
        return { [weak self] in
            guard let self, self.generation == token else { return }
            acknowledgement()
        }
    }

    func cancelPending() {
        generation &+= 1
    }
}
