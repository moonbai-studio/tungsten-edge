import AppKit
import XCTest

@MainActor
final class MainRunLoopTests: XCTestCase {
    override func setUp() {
        super.setUp()
        // Register AppKit's common run-loop modes (`.modalPanel`, `.eventTracking`) when this
        // test suite runs standalone in a hostless unit-test bundle.
        _ = NSApplication.shared
    }

    func testPerformAllowsMainActorWorkInsideNestedModalLoop() {
        let finished = expectation(description: "Nested modal loop finished")
        DispatchQueue.main.async {
            MainRunLoop.perform {
                var ran = false
                Task { @MainActor in
                    ran = true
                    CFRunLoopStop(CFRunLoopGetMain())
                }
                let deadline = Date().addingTimeInterval(1.5)
                while !ran && Date() < deadline {
                    RunLoop.current.run(mode: .modalPanel, before: Date().addingTimeInterval(0.01))
                }
                XCTAssertTrue(ran, "MainActor work must run before the nested modal loop exits")
                finished.fulfill()
            }
        }
        wait(for: [finished], timeout: 3)
    }

    func testRunReturnsSendableResultOnMainActor() async {
        let value = await MainRunLoop.run {
            XCTAssertTrue(Thread.isMainThread)
            return 42
        }
        XCTAssertEqual(value, 42)
    }

    func testModalAlertSchedulerDefersPastMenuTrackingActivatesAndKeepsMainActorAlive() {
        var events: [String] = []
        var trackingActive = true
        var mainActorRanInsideModal = false
        let scheduler = ModalAlertPresentationScheduler(
            schedule: MainRunLoop.perform,
            activate: { events.append("activate") }
        )

        // Simulate SPUDownloadDriver delivering completion on the main dispatch queue while an
        // NSMenuTrackingSession is running in `.eventTracking` mode.
        DispatchQueue.main.async {
            events.append(trackingActive ? "callback-during-tracking" : "callback-after-tracking")
            scheduler.present {
                events.append(trackingActive ? "present-during-tracking" : "present-after-tracking")
                Task { @MainActor in
                    mainActorRanInsideModal = true
                    CFRunLoopStop(CFRunLoopGetMain())
                }
                let modalDeadline = Date().addingTimeInterval(1.5)
                while !mainActorRanInsideModal && Date() < modalDeadline {
                    RunLoop.current.run(mode: .modalPanel, before: Date().addingTimeInterval(0.01))
                }
            }
        }

        let trackingDeadline = Date().addingTimeInterval(0.1)
        while Date() < trackingDeadline {
            RunLoop.current.run(mode: .eventTracking, before: Date().addingTimeInterval(0.01))
        }
        trackingActive = false

        let defaultDeadline = Date().addingTimeInterval(1.5)
        while !events.contains("present-after-tracking") && Date() < defaultDeadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }

        XCTAssertEqual(events, ["callback-during-tracking", "activate", "present-after-tracking"])
        XCTAssertTrue(
            mainActorRanInsideModal,
            "MainActor work must continue running while the deferred modal loop is active"
        )
    }

    func testModalAlertSchedulerDropsPendingPresentationAfterCancel() {
        var events: [String] = []
        var pending: [@MainActor () -> Void] = []
        let scheduler = ModalAlertPresentationScheduler(
            schedule: { pending.append($0) },
            activate: { events.append("activate") }
        )

        scheduler.present { events.append("stale-present") }
        scheduler.cancelPending()
        scheduler.present { events.append("fresh-present") }

        for work in pending { work() }

        XCTAssertEqual(events, ["activate", "fresh-present"])
    }

    func testModalAlertSchedulerSkipsActivationWhenRequested() {
        var events: [String] = []
        let scheduler = ModalAlertPresentationScheduler(
            schedule: { $0() },
            activate: { events.append("activate") }
        )

        scheduler.present(activatesApp: false) { events.append("present") }

        XCTAssertEqual(events, ["present"])
    }
}
