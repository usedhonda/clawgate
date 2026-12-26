import XCTest
@testable import ClawGate

/// Reads the deadline that `start()` really puts on the run loop. Comparing the
/// interval constant with itself would pass even if the timer used another one.
final class MeetingMinutesResumerTimerTests: XCTestCase {
    func testStartSchedulesOneScanAfterAParkedOverviewIsEligibleAgain() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let resumer = MeetingMinutesResumer(store: MeetingStore(root: root), activeIDs: { [] }, resume: { _ in })
        var first: TimeInterval?
        var second: TimeInterval?
        let done = expectation(description: "scheduled")
        // A new thread has a run loop with no other timers.
        Thread.detachNewThread {
            let loop = CFRunLoopGetCurrent()
            let started = CFAbsoluteTimeGetCurrent()
            resumer.start()
            first = CFRunLoopGetNextTimerFireDate(loop, .defaultMode) - started
            resumer.start()
            second = CFRunLoopGetNextTimerFireDate(loop, .defaultMode) - started
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        // Thirty seconds of unanswered reads, then the five minute service wait.
        XCTAssertGreaterThan(first ?? 0, 330)
        XCTAssertEqual(first ?? 0, 360, accuracy: 5)
        XCTAssertEqual(first, second, "starting twice keeps the first timer")
    }
}
