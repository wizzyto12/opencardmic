import XCTest
@testable import OpenCardMic

final class FlowCoordinatorTests: XCTestCase {
    private func inputs(_ edit: (inout FlowInputs) -> Void = { _ in }) -> FlowInputs {
        var i = FlowInputs(accessLimited: false, pairingRequested: false, firmwareRequested: false, firmwareRunning: false,
                           firmwarePairing: false, settingsOpen: false, setupOpen: false)
        edit(&i)
        return i
    }

    func testLockedDeviceTakesEveryOtherSheetAway() {
        XCTAssertEqual(FlowCoordinator.resolve(inputs { $0.accessLimited = true; $0.settingsOpen = true; $0.firmwareRequested = true }), .none)
        XCTAssertEqual(FlowCoordinator.resolve(inputs { $0.accessLimited = true; $0.pairingRequested = true; $0.settingsOpen = true }), .setup)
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
        XCTAssertEqual(FlowCoordinator.resolve(inputs { $0.setupOpen = true; $0.settingsOpen = true }), .settings)
    }

    func testSetupOpensForPairingButNotOverFirmwareSettingsOrItself() {
        XCTAssertTrue(FlowCoordinator.setupShouldOpenForPairing(inputs { $0.pairingRequested = true }))
        XCTAssertFalse(FlowCoordinator.setupShouldOpenForPairing(inputs { $0.pairingRequested = true; $0.firmwarePairing = true }))
        XCTAssertFalse(FlowCoordinator.setupShouldOpenForPairing(inputs()))
        XCTAssertFalse(FlowCoordinator.setupShouldOpenForPairing(inputs { $0.pairingRequested = true; $0.settingsOpen = true }))
        XCTAssertFalse(FlowCoordinator.setupShouldOpenForPairing(inputs { $0.pairingRequested = true; $0.setupOpen = true }),
                       "an open setup sheet shows pairing in place: no second presentation")
    }
}

final class SetupFlowTests: XCTestCase {
    private func stage(_ entry: SetupEntry, _ edit: (inout SetupInputs) -> Void = { _ in }) -> SetupStage {
        var i = SetupInputs(entry: entry)
        edit(&i)
        return SetupFlow.stage(i)
    }

    func testServerOnlyWalksChooseScanManualConfirmDone() {
        XCTAssertEqual(stage(.serverOnly), .chooseServer)
        XCTAssertEqual(stage(.serverOnly) { $0.route = .scan }, .scanServer)
        XCTAssertEqual(stage(.serverOnly) { $0.route = .manual }, .manualServer)
        XCTAssertEqual(stage(.serverOnly) { $0.route = .scan; $0.hasProposal = true }, .confirmServer, "a scanned code is confirmed in place")
        XCTAssertEqual(stage(.serverOnly) { $0.serverConfigured = true; $0.serverJustConnected = true }, .serverDone)
        XCTAssertEqual(stage(.serverOnly) { $0.serverConfigured = true }, .chooseServer, "changing an existing server starts at the choice")
    }

    func testFullEntryGoesFromServerStraightToTheDevice() {
        XCTAssertEqual(stage(.full), .chooseServer)
        XCTAssertEqual(stage(.full) { $0.hasProposal = true }, .confirmServer)
        XCTAssertEqual(stage(.full) { $0.serverConfigured = true; $0.serverJustConnected = true }, .searching, "no extra Done between server and device")
        XCTAssertEqual(stage(.full) { $0.serverConfigured = true; $0.addPhase = .noneFound }, .noneFound)
        XCTAssertEqual(stage(.full) { $0.serverConfigured = true; $0.addPhase = .connecting }, .connectingDevice)
    }

    func testAddDeviceStagesFollowTheControllersPhase() {
        let candidate = Candidate(serial: "S1", name: "Note", peripheralUUID: UUID(), rssi: -50)
        XCTAssertEqual(stage(.addDevice), .searching)
        XCTAssertEqual(stage(.addDevice) { $0.addPhase = .scanning }, .searching)
        XCTAssertEqual(stage(.addDevice) { $0.addPhase = .candidates([candidate]) }, .found)
        XCTAssertEqual(stage(.addDevice) { $0.addPhase = .error("x") }, .deviceError("x"))
        XCTAssertEqual(stage(.addDevice) { $0.deviceJustAdded = true }, .deviceDone)
    }

    func testPairingIsAStateOfTheSameSheetForEveryEntry() {
        XCTAssertEqual(stage(.pairAgain), .pairing)
        XCTAssertEqual(stage(.addDevice) { $0.pairingActive = true; $0.deviceJustAdded = true }, .pairing, "a new device that needs pairing continues in place")
        XCTAssertEqual(stage(.serverOnly) { $0.pairingActive = true }, .pairing)
    }

    func testLargeSheetOnlyForCameraAndKeyboard() {
        XCTAssertTrue(SetupStage.scanServer.needsLargeSheet)
        XCTAssertTrue(SetupStage.manualServer.needsLargeSheet)
        for s in [SetupStage.chooseServer, .confirmServer, .serverDone, .searching, .found, .pairing, .deviceDone] {
            XCTAssertFalse(s.needsLargeSheet)
        }
    }

    func testEntryPointsAndCleanup() {
        XCTAssertEqual(SetupFlow.entryForServerAction(hasCards: false), .full)
        XCTAssertEqual(SetupFlow.entryForServerAction(hasCards: true), .serverOnly)
        XCTAssertTrue(SetupFlow.startsDeviceSearch(entry: .full, serverConnectedNow: true, hasCards: false))
        XCTAssertFalse(SetupFlow.startsDeviceSearch(entry: .serverOnly, serverConnectedNow: true, hasCards: false))
        XCTAssertFalse(SetupFlow.startsDeviceSearch(entry: .full, serverConnectedNow: true, hasCards: true))
        XCTAssertFalse(SetupFlow.shouldCancelAddOnDismiss(addPhase: nil))
        XCTAssertTrue(SetupFlow.shouldCancelAddOnDismiss(addPhase: .connecting))
        XCTAssertTrue(SetupFlow.shouldCancelAddOnDismiss(addPhase: .scanning))
    }
}

final class CopyTests: XCTestCase {
    func testSpecStringsAreExact() {
        XCTAssertEqual(Copy.Pairing.pressTitle, "Press the button on your device 5 times")
        XCTAssertEqual(Copy.Pairing.installedCaption, "Press the button on your device 5 times to reconnect.")
        XCTAssertEqual(Copy.Pairing.successCaption("Card"), "Card is ready to sync.")
        XCTAssertEqual(Copy.Update.updated("99.29.13"), "Updated to v99.29.13")
        XCTAssertEqual(Copy.Update.stillOn("19.29.26"), "Your device is still on v19.29.26.")
        XCTAssertEqual(Copy.Limited.footer, "Recordings stay on the device.")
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


    func testRevisedCopy() {
        XCTAssertEqual(Copy.Update.keepOpenAndNear, "Keep the app open and your phone near the device.")
        XCTAssertEqual(Copy.Update.screenStaysAwake, "Your screen will stay awake.")
        XCTAssertEqual(Copy.Update.installEstimate, "About 1 minute")
        XCTAssertEqual(Copy.Calls.settingsFooter, "Uses significantly more iPhone battery.")
        XCTAssertEqual(Copy.DeviceInfo.checkFailed, "Couldn't check for updates.")
        XCTAssertEqual(Copy.DeviceInfo.checking, "Checking…")
        XCTAssertEqual(Copy.Calls.closedTitle, "Call recording is off")
        XCTAssertEqual(Copy.Calls.closedBody, "OpenCardMic was closed. Open it to keep recording calls.")
    }
}
