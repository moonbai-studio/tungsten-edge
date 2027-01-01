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
                var resumed = false
                Task { @MainActor in
                    resumed = true
                    CFRunLoopStop(CFRunLoopGetMain())
                }
                let deadline = Date().addingTimeInterval(1.5)
                while !resumed && Date() < deadline {
                    RunLoop.current.run(mode: .modalPanel, before: Date().addingTimeInterval(0.01))
                }
                XCTAssertTrue(resumed, "MainActor work must run while a modal loop is active")
                finished.fulfill()
            }
        }
        wait(for: [finished], timeout: 2.0)
    }

    func testRunReturnsResult() async {
        let value = await MainRunLoop.run {
            42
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

        let callbackDeadline = Date().addingTimeInterval(1.5)
        while !events.contains("callback-during-tracking") && Date() < callbackDeadline {
            RunLoop.current.run(mode: .eventTracking, before: Date().addingTimeInterval(0.01))
        }
        // Pump several more tracking turns to verify the deferred presentation stays queued.
        for _ in 0..<3 {
            RunLoop.current.run(mode: .eventTracking, before: Date().addingTimeInterval(0.005))
        }
        XCTAssertEqual(events, ["callback-during-tracking"])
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

    func testModalAlertSchedulerGuardsLateAcknowledgementAfterCancel() {
        var ackCount = 0
        let scheduler = ModalAlertPresentationScheduler(
            schedule: { $0() },
            activate: {}
        )

        let staleAck = scheduler.guarded { ackCount += 1 }
        scheduler.cancelPending()
        staleAck()
        XCTAssertEqual(ackCount, 0, "Stale acknowledgement from an aborted session must be dropped")

        let freshAck = scheduler.guarded { ackCount += 1 }
        freshAck()
        XCTAssertEqual(ackCount, 1, "Active session acknowledgement must still run")
    }
}
