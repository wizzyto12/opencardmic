import XCTest
@testable import OpenCardMic

final class PairingFlowTests: XCTestCase {
    func testPressesDriveThePhaseAndAreClamped() {
        XCTAssertEqual(PairingFlow.phase(forPresses: nil), .waiting(presses: nil))
        XCTAssertEqual(PairingFlow.phase(forPresses: 0), .waiting(presses: 0))
        XCTAssertEqual(PairingFlow.phase(forPresses: 3), .waiting(presses: 3))
        XCTAssertEqual(PairingFlow.phase(forPresses: -2), .waiting(presses: 0))
        XCTAssertEqual(PairingFlow.phase(forPresses: 5), .authenticating)
        XCTAssertEqual(PairingFlow.phase(forPresses: 9), .authenticating)
    }

    func testDotsAndCopy() {
        XCTAssertEqual(PairingFlow.filledDots(.waiting(presses: nil)), 0)
        XCTAssertEqual(PairingFlow.filledDots(.waiting(presses: 3)), 3)
        XCTAssertEqual(PairingFlow.filledDots(.authenticating), 5)
        XCTAssertEqual(PairingFlow.filledDots(.success), 5)
        XCTAssertEqual(PairingFlow.filledDots(.timedOut), 0)
        XCTAssertEqual(PairingFlow.pressesText(nil), "Waiting for device…")
        XCTAssertEqual(PairingFlow.pressesText(3), "3 of 5 presses")
        XCTAssertEqual(PairingFlow.pressesText(7), "5 of 5 presses")
        XCTAssertNil(PairingFlow.progressValue(nil))
        XCTAssertEqual(PairingFlow.progressValue(2), "2 of 5")
    }

    func testAnOpenWindowIsFiveDotsNeverZeroOfFive() {
        XCTAssertEqual(PairingFlow.phase(forStatus: CardPairingState(presses: 0, windowOpen: true)), .authenticating)
        XCTAssertEqual(PairingFlow.phase(forStatus: CardPairingState(presses: 3, windowOpen: false)), .waiting(presses: 3))
        XCTAssertEqual(PairingFlow.advance(.waiting(presses: 4), with: CardPairingState(presses: 0, windowOpen: true)), .authenticating)
        XCTAssertEqual(PairingFlow.advance(.authenticating, with: CardPairingState(presses: 1, windowOpen: false)), .authenticating)
        XCTAssertEqual(PairingFlow.advance(.success, with: CardPairingState(presses: 1, windowOpen: false)), .success)
        XCTAssertEqual(PairingFlow.filledDots(.busy), 0)
    }

    func testThePressCounterIsUsableOnlyAfterTheDeviceAnswered() {
        XCTAssertFalse(PairingFlow.countsPresses(.intro))
        XCTAssertFalse(PairingFlow.countsPresses(.waiting(presses: nil)))
        XCTAssertTrue(PairingFlow.countsPresses(.waiting(presses: 0)))
        XCTAssertFalse(PairingFlow.countsPresses(.authenticating))
    }

    func testARequestIsConsumedOnce() {
        var requests = PairingRequests()
        let r = requests.open(serial: "S1", source: .lockDetected, context: .normal)
        XCTAssertEqual(requests.consume(selectedSerial: "S1", lock: .needsPairing), .start(r))
        XCTAssertEqual(requests.consume(selectedSerial: "S1", lock: .needsPairing), .none, "served: nothing is left to start again")
        XCTAssertNil(requests.pending)
        let second = requests.open(serial: "S1", source: .retry, context: .normal)
        XCTAssertNotEqual(second.id, r.id)
    }

    func testStaleAndForeignRequestsAreRejectedBeforeAnythingIsDisconnected() {
        var requests = PairingRequests()
        let stale = requests.open(serial: "S1", source: .lockDetected, context: .normal)
        XCTAssertEqual(requests.consume(selectedSerial: "S1", lock: .unlocked), .stale(stale),
                       "the lock report is out of date once the device is unlocked")
        let foreign = requests.open(serial: "S1", source: .userPair, context: .normal)
        XCTAssertEqual(requests.consume(selectedSerial: "S2", lock: .needsPairing), .wrongDevice(foreign))
        let tap = requests.open(serial: "S1", source: .userPair, context: .normal)
        XCTAssertEqual(requests.consume(selectedSerial: "S1", lock: .unlocked), .start(tap), "the user's own tap is consent")
        _ = requests.open(serial: "S1", source: .retry, context: .normal)
        requests.clear()
        XCTAssertEqual(requests.consume(selectedSerial: "S1", lock: .needsPairing), .none)
    }

    func testFailuresMapToTimeoutOrRefusal() {
        XCTAssertEqual(PairingFlow.phase(afterFailure: .pairRejected), .refused)
        XCTAssertEqual(PairingFlow.phase(afterFailure: .pairTimedOut), .timedOut)
        XCTAssertEqual(PairingFlow.phase(afterFailure: nil), .timedOut)
    }

    func testSheetOpensOnlyForANewPairingNeededEvent() {
        XCTAssertTrue(PairingFlow.shouldPresent(old: .unlocked, new: .needsPairing, suppressed: false))
        // Repeated status polls with the same lock do not re-present.
        XCTAssertFalse(PairingFlow.shouldPresent(old: .needsPairing, new: .needsPairing, suppressed: false))
        // Results of the user's own attempt are shown inside the sheet, never by opening a new one.
        XCTAssertFalse(PairingFlow.shouldPresent(old: .needsPairing, new: .pairTimedOut, suppressed: false))
        XCTAssertFalse(PairingFlow.shouldPresent(old: .unlocked, new: .pairRejected, suppressed: false))
        XCTAssertFalse(PairingFlow.shouldPresent(old: .unlocked, new: .unlocked, suppressed: false))
        // An install in progress or a running attempt owns its own screen.
        XCTAssertFalse(PairingFlow.shouldPresent(old: .unlocked, new: .needsPairing, suppressed: true))
        // A later lock after an unlock is a new event.
        XCTAssertTrue(PairingFlow.shouldPresent(old: .unlocked, new: .needsPairing, suppressed: false))
    }

    func testLimitedAccessAllowsOnlyBatteryPairReleaseForget() {
        XCTAssertTrue(LimitedAccess.isLimited(lock: .needsPairing, hasCard: true, released: false))
        XCTAssertTrue(LimitedAccess.isLimited(lock: .pairTimedOut, hasCard: true, released: false))
        XCTAssertTrue(LimitedAccess.isLimited(lock: .pairRejected, hasCard: true, released: false))
        XCTAssertFalse(LimitedAccess.isLimited(lock: .unlocked, hasCard: true, released: false))
        XCTAssertFalse(LimitedAccess.isLimited(lock: .needsPairing, hasCard: true, released: true))
        XCTAssertFalse(LimitedAccess.isLimited(lock: .needsPairing, hasCard: false, released: false))
        let allowed: [LimitedAction] = [.showBattery, .pair, .release, .forget]
        let blocked: [LimitedAction] = [.sync, .autoSync, .uploadFromDevice, .callRecording, .cleanup,
                                        .diagnostics, .firmware, .settings, .deviceInfo]
        for a in allowed { XCTAssertTrue(LimitedAccess.allows(a, limited: true), "\(a)") }
        for a in blocked {
            XCTAssertFalse(LimitedAccess.allows(a, limited: true), "\(a)")
            XCTAssertTrue(LimitedAccess.allows(a, limited: false), "\(a)")
        }
    }

    func testDeviceRowSubtitle() {
        XCTAssertEqual(DeviceRowText.subtitle(released: false, battery: 96), "96%")
        XCTAssertEqual(DeviceRowText.subtitle(released: true, battery: 96), "Released · 96%")
        XCTAssertEqual(DeviceRowText.subtitle(released: true, battery: nil), "Released")
        XCTAssertEqual(DeviceRowText.subtitle(released: false, battery: nil), "Battery unavailable")
    }
}
