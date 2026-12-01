import XCTest
@testable import OpenCardMic

final class HomeLogicTests: XCTestCase {
    func testDuration() {
        XCTAssertEqual(Fmt.duration(768), "12:48")
        XCTAssertEqual(Fmt.duration(4368), "1:12:48")
        XCTAssertEqual(Fmt.duration(5), "0:05")
        XCTAssertEqual(Fmt.duration(-3), "0:00")
    }

    func testSpokenDuration() {
        XCTAssertEqual(Fmt.spokenDuration(768), "12 minutes 48 seconds")
        XCTAssertEqual(Fmt.spokenDuration(3601), "1 hour 1 second")
        XCTAssertEqual(Fmt.spokenDuration(0), "0 seconds")
    }

    func testSize() {
        XCTAssertEqual(Fmt.size(6_100_000), "6.1 MB")
        XCTAssertEqual(Fmt.size(2_000_000), "2 MB")
        XCTAssertEqual(Fmt.size(999), "999 B")
        XCTAssertEqual(Fmt.size(185_000), "185 KB")
        XCTAssertEqual(Fmt.size(3_624_000), "3.6 MB")
    }

    func testSpeed() {
        XCTAssertEqual(Fmt.speed(185_300), "185 KB/s")
        XCTAssertEqual(Fmt.speed(1_250_000), "1.3 MB/s")
        XCTAssertEqual(Fmt.speed(500), "500 B/s")
        XCTAssertNil(Fmt.speed(0))
        XCTAssertNil(Fmt.speed(.infinity))
        XCTAssertNil(Fmt.speed(.nan))
    }

    func testEta() {
        XCTAssertEqual(Fmt.eta(11.2), "About 12 sec left")
        XCTAssertEqual(Fmt.eta(59.0), "About 59 sec left")
        XCTAssertEqual(Fmt.eta(60.5), "About 2 min left")
        XCTAssertEqual(Fmt.eta(3599), "About 60 min left")
        XCTAssertEqual(Fmt.eta(3600), "About 1 hr left")
        XCTAssertEqual(Fmt.eta(3601), "About 2 hr left")
        XCTAssertNil(Fmt.eta(nil))
        XCTAssertNil(Fmt.eta(-1))
        XCTAssertNil(Fmt.eta(.infinity))
        XCTAssertNil(Fmt.eta(0))
    }

    func testPercent() {
        XCTAssertEqual(Fmt.percent(0.639), 63)
        XCTAssertEqual(Fmt.percent(1.5), 100)
        XCTAssertEqual(Fmt.percent(-1), 0)
        XCTAssertEqual(Fmt.percent(.nan), 0)
    }

    func testRowDate() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        let d = RecordingName.date(from: "20261201_140500.asr", calendar: cal)
        XCTAssertEqual(d.map { Fmt.rowDate($0) }, "Dec 1, 14:05")
    }

    func testIdleHeadlinePriority() {
        let done: [RecordingState] = [.onServer, .uploaded]
        XCTAssertEqual(HomeLogic.idleHeadline(states: [.onServer, .failed("x")], pending: 2, lastSyncOK: true,
                                              serverOK: true, hasLastSync: true), .someFailed)
        XCTAssertEqual(HomeLogic.idleHeadline(states: done, pending: 1, lastSyncOK: true,
                                              serverOK: true, hasLastSync: true), .waitingToUpload)
        XCTAssertEqual(HomeLogic.idleHeadline(states: done, pending: 0, lastSyncOK: true,
                                              serverOK: true, hasLastSync: true), .upToDate)
        XCTAssertEqual(HomeLogic.idleHeadline(states: done, pending: 0, lastSyncOK: true,
                                              serverOK: false, hasLastSync: true), .ready)
        XCTAssertEqual(HomeLogic.idleHeadline(states: [], pending: 0, lastSyncOK: true,
                                              serverOK: true, hasLastSync: true), .ready)
        XCTAssertEqual(HomeLogic.idleHeadline(states: done, pending: 0, lastSyncOK: false,
                                              serverOK: true, hasLastSync: true), .didntFinish)
        XCTAssertEqual(HomeLogic.idleHeadline(states: [], pending: 0, lastSyncOK: false,
                                              serverOK: true, hasLastSync: false), .ready)
        XCTAssertEqual(IdleHeadline.someFailed.text, "Some recordings couldn't be transferred")
    }

    func testRecordingsCaption() {
        let states: [RecordingState] = [.onServer, .uploaded, .downloading(0.5), .pendingUpload, .failed("x")]
        XCTAssertEqual(HomeLogic.recordingsCaption(states: states, running: true), "2 remaining")
        XCTAssertEqual(HomeLogic.recordingsCaption(states: states, running: false), "2 uploaded")
        XCTAssertEqual(HomeLogic.recordingsCaption(states: [.onServer], running: true), "1 uploaded")
    }

    func testBannerTable() {
        XCTAssertEqual(HomeLogic.banner(status: .notConfigured, pending: 0, running: false), .connectServer)
        XCTAssertEqual(HomeLogic.banner(status: .unauthorized, pending: 3, running: false), .wrongKey)
        XCTAssertEqual(HomeLogic.banner(status: .unreachable, pending: 1, running: false), .waiting(1))
        XCTAssertEqual(HomeLogic.banner(status: .unreachable, pending: 0, running: false), .unavailable)
        XCTAssertEqual(HomeLogic.banner(status: .checking, pending: 2, running: false), .checking)
        XCTAssertNil(HomeLogic.banner(status: .checking, pending: 0, running: false))
        XCTAssertNil(HomeLogic.banner(status: .ok("S"), pending: 0, running: false))
        XCTAssertNil(HomeLogic.banner(status: .ok("S"), pending: 2, running: true))
        XCTAssertEqual(HomeLogic.banner(status: .ok("S"), pending: 2, running: false), .waiting(2))
    }

    func testWaitingTextAndStateText() {
        XCTAssertEqual(HomeLogic.waitingText(1), "1 recording waiting to upload")
        XCTAssertEqual(HomeLogic.waitingText(4), "4 recordings waiting to upload")
        XCTAssertEqual(HomeLogic.stateAccessibility(.downloading(0.426)), "Downloading, 42 percent")
        XCTAssertEqual(HomeLogic.stateAccessibility(.failed("HTTP 500")), "Error: HTTP 500")
        XCTAssertEqual(RecordingState.failed("x").label, "Error: x")
        XCTAssertEqual(RecordingState.onServer.label, "On server")
    }

    func testSetupErrorsAreEnglish() {
        XCTAssertEqual(SetupURIError.missingToken.errorDescription, "Missing access key")
        XCTAssertEqual(SetupURIError.invalidURL.errorDescription, "Invalid server address")
    }
}
