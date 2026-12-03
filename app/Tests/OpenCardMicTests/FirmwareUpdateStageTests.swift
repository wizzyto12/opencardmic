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

final class UpdateCopyTests: XCTestCase {
    func testHeadingsFollowTheBoard() {
        XCTAssertEqual(UpdateCopy.heading(.ready, required: false).title, "Update available")
        XCTAssertEqual(UpdateCopy.heading(.ready, required: true).title, "Update required")
        XCTAssertEqual(UpdateCopy.heading(.downloading, required: false).caption, "Keep your device near your iPhone.")
        XCTAssertEqual(UpdateCopy.heading(.installing, required: false).title, "Installing")
        XCTAssertEqual(UpdateCopy.heading(.installing, required: false).caption, "Keep your iPhone near the device.")
        XCTAssertEqual(UpdateCopy.heading(.restarting, required: false).title, "Restarting the device")
        XCTAssertEqual(UpdateCopy.heading(.verifying, required: false).title, "Checking the update")
        XCTAssertEqual(UpdateCopy.heading(.done, required: false).title, "Device updated")
        XCTAssertEqual(UpdateCopy.heading(.failed, required: false).title, "Update didn't finish")
    }

    func testInstalledVersionOnlyBeforeTheApply() {
        XCTAssertTrue(UpdateCopy.showsInstalledVersion(.ready))
        XCTAssertTrue(UpdateCopy.showsInstalledVersion(.installing))
        for s in [FirmwareUpdateStage.restarting, .pairAgain, .verifying, .done, .failed] {
            XCTAssertFalse(UpdateCopy.showsInstalledVersion(s), "\(s)")
        }
    }

    func testLaterOnlyWhereTheBoardHasIt() {
        XCTAssertTrue(UpdateCopy.offersLater(.ready))
        XCTAssertTrue(UpdateCopy.offersLater(.blocked))
        XCTAssertTrue(UpdateCopy.offersLater(.failed))
        XCTAssertFalse(UpdateCopy.offersLater(.installing))
        XCTAssertFalse(UpdateCopy.offersLater(.verifying))
    }

    func testDeviceRowSubtitleWithCharge() {
        let on = ChargeIndicator(charging: true, usb: false)
        XCTAssertEqual(DeviceRowText.subtitle(released: false, battery: 70, indicator: on), "70% · Charging")
        XCTAssertEqual(DeviceRowText.subtitle(released: false, battery: 70, indicator: nil), "70%")
        XCTAssertEqual(DeviceRowText.subtitle(released: false, battery: nil, indicator: on), "Battery unavailable")
    }
}
