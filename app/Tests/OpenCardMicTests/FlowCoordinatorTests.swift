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
