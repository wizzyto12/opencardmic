import XCTest
@testable import OpenCardMic

final class HomeCardLogicTests: XCTestCase {
    private func kind(probing: Bool = false, stuck: Bool = false, restart: Bool = false,
                      heartbeat: Bool = false, problem: String? = nil) -> DeviceStatusKind {
        return DeviceStatusKind.resolve(probing: probing, stuck: stuck, restartActive: restart,
                                        heartbeatNotice: heartbeat, linkProblem: problem)
    }

    func testStatusPriority() {
        XCTAssertEqual(kind(), .headline)
        XCTAssertEqual(kind(problem: "x"), .linkProblem("x"))
        XCTAssertEqual(kind(heartbeat: true, problem: "x"), .heartbeatDeclined)
        XCTAssertEqual(kind(stuck: true, heartbeat: true, problem: "x"), .stuck)
        XCTAssertEqual(kind(restart: true), .stuck)
        XCTAssertEqual(kind(probing: true, stuck: true, heartbeat: true, problem: "x"), .checking)
    }

    func testUpdateNoticeNeverDisplacesATransfer() {
        XCTAssertTrue(HomeUpdateNotice.visible(required: true, transferActive: true))
        XCTAssertTrue(HomeUpdateNotice.visible(required: true, transferActive: false))
        XCTAssertTrue(HomeUpdateNotice.visible(required: false, transferActive: false))
        XCTAssertFalse(HomeUpdateNotice.visible(required: false, transferActive: true))
    }

    func testSeparatorStartsUnderTheText() {
        XCTAssertEqual(RecordingRowMetrics.separatorInset,
                       RecordingRowMetrics.leadingPadding + RecordingRowMetrics.leadingLane + RecordingRowMetrics.laneGap)
        XCTAssertEqual(RecordingRowMetrics.separatorInset, 60)
        XCTAssertGreaterThanOrEqual(RecordingRowMetrics.leadingLane, 44)
        XCTAssertEqual(RecordingRowMetrics.minimumHeight, 68)
    }
}
