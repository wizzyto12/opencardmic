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
    /// Done clears the sheet's entry before the sheet's own teardown runs. If the pairing request were still open in that
    /// gap, the coordinator would open a second pairing sheet; the controller therefore withdraws it first.
    func testDoneWithdrawsThePairingRequestBeforeTheSheetIsGone() {
        var stale = FlowInputs(accessLimited: false, pairingRequested: true, firmwareRequested: false, firmwareRunning: false,
                               firmwarePairing: false, settingsOpen: false, setupOpen: true)
        stale.setupOpen = false
        XCTAssertTrue(FlowCoordinator.setupShouldOpenForPairing(stale), "the gap that reopened the sheet on the phone")

        var inOrder = stale
        inOrder.pairingRequested = false
        XCTAssertFalse(FlowCoordinator.setupShouldOpenForPairing(inOrder))
        XCTAssertEqual(FlowCoordinator.resolve(inOrder), .none)

        var requests = PairingRequests()
        _ = requests.open(serial: "S1", source: .lockDetected, context: .normal)
        requests.clear()
        XCTAssertNil(requests.pending, "clearing is synchronous: nothing remains for a later appearance to start")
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

    func testLargeSheetOnlyForTheKeyboardOrAccessibilityText() {
        XCTAssertTrue(SetupFlow.needsLargeSheet(stage: .manualServer, keyboardUp: true, accessibility: false))
        XCTAssertFalse(SetupFlow.needsLargeSheet(stage: .manualServer, keyboardUp: false, accessibility: false),
                       "no keyboard: the manual step hugs its content, no blank area")
        XCTAssertTrue(SetupFlow.needsLargeSheet(stage: .manualServer, keyboardUp: false, accessibility: true))
        for s in [SetupStage.chooseServer, .scanServer, .confirmServer, .serverDone, .searching, .found, .pairing, .deviceDone] {
            XCTAssertFalse(SetupFlow.needsLargeSheet(stage: s, keyboardUp: true, accessibility: false))
            XCTAssertFalse(SetupFlow.needsLargeSheet(stage: s, keyboardUp: false, accessibility: true))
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
        XCTAssertEqual(Copy.Setup.scanQR, "Scan QR Code")
        XCTAssertEqual(Copy.Setup.confirmTitle, "Upload recordings here?")
        XCTAssertEqual(Copy.Pairing.pair, "Pair")
        XCTAssertEqual(Copy.Update.updated("99.29.13"), "Updated to v99.29.13")
        XCTAssertEqual(Copy.Limited.footer, "Recordings stay on the device.")
    }
}

final class SheetMotionTests: XCTestCase {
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
