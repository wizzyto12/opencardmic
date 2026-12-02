import XCTest
@testable import OpenCardMic

final class FlowCoordinatorTests: XCTestCase {
    private func inputs(_ edit: (inout FlowInputs) -> Void = { _ in }) -> FlowInputs {
        var i = FlowInputs(accessLimited: false, pairingRequested: false, firmwareRequested: false, firmwareRunning: false,
                           firmwarePairing: false, settingsOpen: false, setupOpen: false, addOpen: false)
        edit(&i)
        return i
    }

    func testLockedDeviceTakesEveryOtherSheetAway() {
        XCTAssertEqual(FlowCoordinator.resolve(inputs { $0.accessLimited = true; $0.settingsOpen = true; $0.firmwareRequested = true }), .none)
        XCTAssertEqual(FlowCoordinator.resolve(inputs { $0.accessLimited = true; $0.pairingRequested = true; $0.settingsOpen = true }), .pairing)
    }

    func testRunningOrPairingFirmwareKeepsItsSheetEvenWhenLocked() {
        XCTAssertEqual(FlowCoordinator.resolve(inputs { $0.accessLimited = true; $0.firmwarePairing = true; $0.pairingRequested = true }), .firmware)
        XCTAssertEqual(FlowCoordinator.resolve(inputs { $0.firmwareRunning = true; $0.settingsOpen = true }), .firmware)
    }

    func testOrdinaryPrecedence() {
        XCTAssertEqual(FlowCoordinator.resolve(inputs()), .none)
        XCTAssertEqual(FlowCoordinator.resolve(inputs { $0.firmwareRequested = true; $0.settingsOpen = true }), .firmware)
        XCTAssertEqual(FlowCoordinator.resolve(inputs { $0.settingsOpen = true }), .settings)
        XCTAssertEqual(FlowCoordinator.resolve(inputs { $0.setupOpen = true }), .setup)
        XCTAssertEqual(FlowCoordinator.resolve(inputs { $0.addOpen = true; $0.settingsOpen = true }), .addDevice)
    }

    func testPairingSheetIsNotPresentedOverTheFirmwareSheet() {
        XCTAssertTrue(FlowCoordinator.pairingPresented(inputs { $0.pairingRequested = true }))
        XCTAssertFalse(FlowCoordinator.pairingPresented(inputs { $0.pairingRequested = true; $0.firmwarePairing = true }))
        XCTAssertFalse(FlowCoordinator.pairingPresented(inputs()))
        XCTAssertFalse(FlowCoordinator.pairingPresented(inputs { $0.pairingRequested = true; $0.settingsOpen = true }))
    }
}

final class CopyTests: XCTestCase {
    func testSpecStringsAreExact() {
        XCTAssertEqual(Copy.Pairing.pressTitle, "Press the button on your device 5 times")
        XCTAssertEqual(Copy.Pairing.installedCaption, "Press the button on your device 5 times to reconnect.")
        XCTAssertEqual(Copy.Pairing.successCaption("Card"), "Card is ready to sync.")
        XCTAssertEqual(Copy.Update.updated("99.29.13"), "Updated to v99.29.13")
        XCTAssertEqual(Copy.Update.stillOn("19.29.26"), "Your device is still on v19.29.26.")
        XCTAssertEqual(Copy.Limited.footer, "Release disconnects the device. Recordings stay on it.")
    }
}

final class SheetMotionTests: XCTestCase {
    func testPairingMotionMatchesTheSpec() {
        XCTAssertEqual(PairingMotion.fillDuration, 0.30)
        XCTAssertEqual(PairingMotion.popScale, 1.10)
        XCTAssertEqual(PairingMotion.popSpringResponse, 0.65)
        XCTAssertEqual(PairingMotion.popSpringDamping, 0.90)
        XCTAssertEqual(PairingMotion.popSpringBlend, 0.12)
        XCTAssertEqual(PairingMotion.popReleaseDelay, 0.24)
        XCTAssertEqual(PairingMotion.sweepDuration, 0.45)
        XCTAssertEqual(PairingMotion.checkmarkDuration, 0.36)
        XCTAssertEqual(PairingMotion.checkmarkStartScale, 0.96)
        XCTAssertEqual(PairingMotion.detentDuration, 0.35)
        XCTAssertEqual(PairingMotion.sweepDelay(index: 3, reduceMotion: false), 0.24, accuracy: 1e-9)
        XCTAssertEqual(PairingMotion.sweepDelay(index: 3, reduceMotion: true), 0, "no stagger with Reduce Motion")
    }

    func testTimelineAfterTheFifthPress() {
        let normal = PairingMotion.timeline(reduceMotion: false)
        XCTAssertEqual(normal.greenStart, 0.70, accuracy: 1e-9)
        XCTAssertEqual(PairingMotion.sweepEnd(dots: 5, reduceMotion: false), 0.77, accuracy: 1e-9, "the sweep finishes 0.77 s after it starts")
        XCTAssertEqual(normal.checkmarkStart, 1.77, accuracy: 0.05, "about 1.8 s after the fifth press (7.30 s in the preview)")
        let reduced = PairingMotion.timeline(reduceMotion: true)
        XCTAssertEqual(reduced.greenStart, 0.70, accuracy: 1e-9)
        XCTAssertEqual(reduced.checkmarkStart, 1.10, accuracy: 0.001, "6.60 s in the preview, 1.10 s after the fifth press")
        XCTAssertLessThan(reduced.checkmarkStart, normal.checkmarkStart)
    }

    func testCompactDetentHeightsAreTheSpecsTableMinusTheReferenceInset() {
        XCTAssertEqual(SheetHeights.height(.introOrSuccess), 366)
        XCTAssertEqual(SheetHeights.height(.presses), 426)
        XCTAssertEqual(SheetHeights.height(.timeoutOrRefused), 386)
        XCTAssertEqual(SheetHeights.height(SheetHeights.Update.available), 386)
        XCTAssertEqual(SheetHeights.height(SheetHeights.Update.blocked), 406)
        XCTAssertEqual(SheetHeights.height(SheetHeights.Update.downloading), 366)
        XCTAssertEqual(SheetHeights.height(SheetHeights.Update.installing), 426)
        XCTAssertEqual(SheetHeights.height(SheetHeights.Update.restartingOrUpdated), 306)
        XCTAssertEqual(SheetHeights.height(SheetHeights.Update.pairing), 426)
        XCTAssertEqual(SheetHeights.height(SheetHeights.Update.failed), 366)
        XCTAssertEqual(SheetHeights.pairing(for: .intro), .introOrSuccess)
        XCTAssertEqual(SheetHeights.pairing(for: .success), .introOrSuccess)
        XCTAssertEqual(SheetHeights.pairing(for: .waiting(presses: 2)), .presses)
        XCTAssertEqual(SheetHeights.pairing(for: .authenticating), .presses)
        XCTAssertEqual(SheetHeights.pairing(for: .timedOut), .timeoutOrRefused)
        XCTAssertEqual(SheetHeights.pairing(for: .refused), .timeoutOrRefused)
    }

    func testRevisedCopy() {
        XCTAssertEqual(Copy.Update.keepOpenAndNear, "Keep the app open and your phone near the device.")
        XCTAssertEqual(Copy.Update.screenStaysAwake, "Your screen will stay awake.")
        XCTAssertEqual(Copy.Update.installEstimate, "About 1 minute")
        XCTAssertEqual(Copy.Calls.settingsFooter, "Starts and stops recording for calls from any app. Uses noticeably more battery.")
        XCTAssertEqual(Copy.DeviceInfo.checkFailed, "Couldn't check for updates.")
        XCTAssertEqual(Copy.DeviceInfo.checking, "Checking…")
        XCTAssertEqual(Copy.Calls.closedTitle, "Call recording is off")
        XCTAssertEqual(Copy.Calls.closedBody, "OpenCardMic was closed. Open it to keep recording calls.")
    }
}
