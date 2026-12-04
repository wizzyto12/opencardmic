import XCTest
@testable import OpenCardMic

final class RecordStopSyncTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 600_000_000)
    private func at(_ s: TimeInterval) -> Date { return t0.addingTimeInterval(s) }

    // MARK: classification

    func testAButtonStopCompletionWithNoTransactionIsAStop() {
        let name = Array("20261204_101500.asr".utf8)
        let payload: [UInt8] = [0x00, 0x01, 0x01, 0x2C] + name
        let stopped = RecordStopClassifier.fromControlFrame(payload: payload, inFlight: false, waiterPending: false)
        XCTAssertEqual(stopped, StoppedRecording(filename: "20261204_101500.asr", durationS: 300))
    }

    func testAReplyToOurOwnStopIsNotAStop() {
        let payload: [UInt8] = [0x00, 0x01, 0x00, 0x0A] + Array("20261204_101500.asr".utf8)
        XCTAssertNil(RecordStopClassifier.fromControlFrame(payload: payload, inFlight: true, waiterPending: false))
        XCTAssertNil(RecordStopClassifier.fromControlFrame(payload: payload, inFlight: false, waiterPending: true))
    }

    func testARefusedStopIsNotAStop() {
        XCTAssertNil(RecordStopClassifier.fromControlFrame(payload: [0x00, 0x00], inFlight: false, waiterPending: false))
        XCTAssertNil(RecordStopClassifier.fromControlFrame(payload: [], inFlight: false, waiterPending: false))
    }

    func testTheCardsCapNoticeIsAStop() {
        let notice = CardProtocol.parseRecordingStoppedNotice([0x01, 0x00] + Array("20261204_050000.asr".utf8))
        let stopped = notice.flatMap { RecordStopClassifier.fromNotice($0) }
        XCTAssertEqual(stopped?.filename, "20261204_050000.asr")
        XCTAssertNil(RecordStopClassifier.fromNotice(StartRecordReply(ok: false, state: nil, filename: nil)))
    }

    // MARK: stop to sync plan

    func testNothingPendingIsIdle() {
        var p = StopSyncPlan()
        XCTAssertEqual(p.evaluate(at: at(0), blockers: StopSyncBlockers()), .idle)
        XCTAssertNil(p.nextLook(at: at(0)))
    }

    func testAStopFiresAfterTheDebounce() {
        var p = StopSyncPlan()
        p.noteStop(at: at(0))
        XCTAssertEqual(p.evaluate(at: at(2), blockers: StopSyncBlockers()), .wait)
        XCTAssertEqual(p.evaluate(at: at(3), blockers: StopSyncBlockers()), .fire)
        p.started()
        XCTAssertEqual(p.evaluate(at: at(4), blockers: StopSyncBlockers()), .idle)
    }

    func testRepeatedStopsPushTheDebounceBack() {
        var p = StopSyncPlan()
        p.noteStop(at: at(0))
        p.noteStop(at: at(2))
        XCTAssertEqual(p.evaluate(at: at(3), blockers: StopSyncBlockers()), .wait)
        XCTAssertEqual(p.evaluate(at: at(5), blockers: StopSyncBlockers()), .fire)
    }

    func testACallDefersTheSyncUntilItEnds() {
        var p = StopSyncPlan()
        p.noteStop(at: at(0))
        var b = StopSyncBlockers()
        b.callActive = true
        XCTAssertEqual(p.evaluate(at: at(10), blockers: b), .wait)
        XCTAssertEqual(p.evaluate(at: at(60), blockers: b), .wait)
        b.callActive = false
        XCTAssertEqual(p.evaluate(at: at(61), blockers: b), .fire)
    }

    func testRunUpdateLockPairingAndBackgroundAlsoHold() {
        for keyPath in [\StopSyncBlockers.runActive, \.firmwareBusy, \.lockedOrPairing, \.background] {
            var p = StopSyncPlan()
            p.noteStop(at: at(0))
            var b = StopSyncBlockers()
            b[keyPath: keyPath] = true
            XCTAssertEqual(p.evaluate(at: at(10), blockers: b), .wait)
            b[keyPath: keyPath] = false
            XCTAssertEqual(p.evaluate(at: at(11), blockers: b), .fire)
        }
    }

    func testAutomaticOffDropsItAndSoDoesWaitingTooLong() {
        var p = StopSyncPlan()
        p.noteStop(at: at(0))
        var off = StopSyncBlockers()
        off.autoSyncOn = false
        XCTAssertEqual(p.evaluate(at: at(5), blockers: off), .idle)
        XCTAssertFalse(p.isPending)

        p.noteStop(at: at(0))
        var busy = StopSyncBlockers()
        busy.callActive = true
        XCTAssertEqual(p.evaluate(at: at(StopSyncPlan.giveUpAfter + 1), blockers: busy), .idle)
        XCTAssertFalse(p.isPending)
    }

    func testAFireThatStartedNoRunStaysArmedAndRetriesEvery5Seconds() {
        var p = StopSyncPlan()
        p.noteStop(at: at(0))
        XCTAssertEqual(p.evaluate(at: at(3), blockers: StopSyncBlockers()), .fire)
        XCTAssertTrue(p.isPending, "no run started yet, so the stop stays armed")
        XCTAssertEqual(p.evaluate(at: at(5), blockers: StopSyncBlockers()), .wait)
        XCTAssertEqual(p.evaluate(at: at(8), blockers: StopSyncBlockers()), .fire)
        XCTAssertEqual(p.evaluate(at: at(13), blockers: StopSyncBlockers()), .fire)
        XCTAssertEqual(p.nextLook(at: at(13)), 5)
    }

    func testARunThatStartedServesTheStop() {
        var p = StopSyncPlan()
        p.noteStop(at: at(0))
        XCTAssertEqual(p.evaluate(at: at(3), blockers: StopSyncBlockers()), .fire)
        p.started()
        XCTAssertFalse(p.isPending)
        XCTAssertEqual(p.evaluate(at: at(8), blockers: StopSyncBlockers()), .idle)
    }

    func testRetriesStopAtTheTenMinuteWindow() {
        var p = StopSyncPlan()
        p.noteStop(at: at(0))
        var t: TimeInterval = 3
        while p.evaluate(at: at(t), blockers: StopSyncBlockers()) == .fire { t += 5 }
        XCTAssertGreaterThan(t, StopSyncPlan.giveUpAfter)
        XCTAssertFalse(p.isPending)
    }

    // MARK: list poll

    func testPollRunsAtOnceThenEvery30Seconds() {
        var poll = ServerListPoll()
        XCTAssertEqual(poll.nextDelay(at: at(0), foreground: true, hasServer: true), 0)
        poll.noteRefresh(at: at(0))
        XCTAssertEqual(poll.nextDelay(at: at(10), foreground: true, hasServer: true), 20)
        XCTAssertEqual(poll.nextDelay(at: at(31), foreground: true, hasServer: true), 0)
    }

    func testPollStopsInTheBackgroundAndWithoutServer() {
        let poll = ServerListPoll()
        XCTAssertNil(poll.nextDelay(at: at(0), foreground: false, hasServer: true))
        XCTAssertNil(poll.nextDelay(at: at(0), foreground: true, hasServer: false))
    }

    func testAnyRefreshResetsTheClockAndUploadsAreSpaced() {
        var poll = ServerListPoll()
        XCTAssertTrue(poll.allowsRefreshAfterUpload(at: at(0)))
        poll.noteRefresh(at: at(0))
        XCTAssertFalse(poll.allowsRefreshAfterUpload(at: at(2)))
        XCTAssertTrue(poll.allowsRefreshAfterUpload(at: at(5)))
        poll.noteRefresh(at: at(20))
        XCTAssertEqual(poll.nextDelay(at: at(25), foreground: true, hasServer: true), 25)
    }

    // MARK: wiring

    func testCardSessionHooksTheStopCompletionAndTheControllerSyncsFromIt() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let candidates = [here.appendingPathComponent("../../Sources/OpenCardMic"), here.appendingPathComponent("../../../app/Sources/OpenCardMic")]
        guard let dir = candidates.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("CardSession.swift").path) }) else { throw XCTSkip("source not found") }
        let session = try String(contentsOf: dir.appendingPathComponent("CardSession.swift"), encoding: .utf8)
        XCTAssertTrue(session.contains("RecordStopClassifier.fromControlFrame"))
        XCTAssertTrue(session.contains("onRecordingStopCompleted?(stopped)"))
        let features = try String(contentsOf: dir.appendingPathComponent("SyncController+Features.swift"), encoding: .utf8)
        XCTAssertTrue(features.contains("noteRecordingStopped(StoppedRecording(filename: reply.filename"))
    }
}
