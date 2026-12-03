import XCTest
@testable import OpenCardMic

final class FirmwareUpdateStageTests: XCTestCase {
    private func run(_ p: FirmwarePhase, cancelable: Bool = false) -> FirmwareUiState {
        return .running(FirmwareProgress(phase: p, fraction: 0.5, cancelable: cancelable))
    }

    private func stage(_ s: FirmwareUiState, release: Bool = true, checking: Bool = false, slot: FirmwareSlot? = .clear) -> FirmwareUpdateStage {
        return FirmwareUpdateStage.resolve(state: s, hasRelease: release, checking: checking, slot: slot)
    }

    func testHappyPathOrder() {
        let stages: [FirmwareUpdateStage] = [
            stage(.ready, release: false, checking: true),
            stage(.ready),
            stage(run(.downloading)),
            stage(run(.installing)),
            stage(run(.restarting)),
            stage(.pairing),
            stage(.verifying),
            stage(.done("1.2.3")),
        ]
        XCTAssertEqual(stages.compactMap { $0.pathIndex }, Array(0...7))
    }

    func testBlockersAndUpToDate() {
        XCTAssertEqual(stage(.ready, release: false), .upToDate)
        XCTAssertEqual(stage(.ready, slot: .readFailed), .blocked)
        XCTAssertEqual(stage(.ready, slot: .checking), .blocked)
        XCTAssertEqual(stage(.ready, checking: true, slot: .checking), .checking)
        XCTAssertEqual(stage(.ready, slot: nil), .checking)
    }

    func testOnlyDeviceWritingStagesLock() {
        let locked: [FirmwareUpdateStage] = [.downloading, .installing, .restarting]
        for s in [FirmwareUpdateStage.checking, .upToDate, .ready, .blocked, .downloading, .installing, .restarting,
                  .pairAgain, .verifying, .done, .failed] {
            XCTAssertEqual(s.isLocked, locked.contains(s), "\(s)")
            XCTAssertFalse(s.autoCloses)
        }
    }

    func testTerminalStages() {
        XCTAssertTrue(FirmwareUpdateStage.done.isTerminal)
        XCTAssertTrue(FirmwareUpdateStage.failed.isTerminal)
        XCTAssertFalse(FirmwareUpdateStage.verifying.isTerminal)
        XCTAssertFalse(FirmwareUpdateStage.pairAgain.isTerminal)
    }

    func testFailureCaptionNeverNamesAVersion() {
        XCTAssertEqual(FirmwareFailureCaption.make(reason: "  Lost connection  "), "Lost connection")
        XCTAssertFalse(FirmwareFailureCaption.make(reason: "").contains("still on"))
    }
}
