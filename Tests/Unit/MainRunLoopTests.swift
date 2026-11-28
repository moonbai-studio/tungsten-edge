import AppKit
import XCTest

@MainActor
final class MainRunLoopTests: XCTestCase {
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
}
