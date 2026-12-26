import XCTest
@testable import ClawGate

final class MeetingRecoveryTimingTests: XCTestCase {
    func testSlowOverviewPassKeepsFullServiceWaitBeforeNextScan() {
        // The service wait starts after the reads. The scan clock starts before them.
        // Keep the spec's deadlines independent of the shared production constant.
        let readSeconds: TimeInterval = 30
        let eligibleAt = readSeconds + PetModel.minutesServiceRecoverySeconds
        XCTAssertEqual(eligibleAt, 330)
        XCTAssertEqual(MeetingMinutesResumer.intervalSeconds, 360)
    }
}
