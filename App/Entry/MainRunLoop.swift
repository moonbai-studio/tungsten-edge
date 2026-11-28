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
