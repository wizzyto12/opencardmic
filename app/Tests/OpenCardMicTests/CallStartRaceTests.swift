import XCTest
@testable import OpenCardMic

final class CallStartRaceTests: XCTestCase {
    private func sourceDir() throws -> URL {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let candidates = [here.appendingPathComponent("../../Sources/OpenCardMic"), here.appendingPathComponent("../../../app/Sources/OpenCardMic")]
        guard let dir = candidates.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("CardSession.swift").path) }) else { throw XCTSkip("source not found") }
        return dir
    }

    func testAReplyDuringTheWriteBelongsToTheStartInFlight() {
        var t = RequestTracker()
        t.begin(CardProtocol.opStartRecord)
        XCTAssertEqual(RecordFrameClassifier.classify(inFlight: t.isInFlight(CardProtocol.opStartRecord), waiterPending: false), .reply)
        t.end(CardProtocol.opStartRecord)
        XCTAssertFalse(t.isInFlight(CardProtocol.opStartRecord))
    }

    func testAnUnsolicitedStopWithNoTransactionIsADeviceNotice() {
        XCTAssertEqual(RecordFrameClassifier.classify(inFlight: false, waiterPending: false), .deviceNotice)
        XCTAssertEqual(RecordFrameClassifier.classify(inFlight: false, waiterPending: true), .reply)
    }

    func testAfterATimeoutALateFrameIsNoLongerAReply() {
        var t = RequestTracker()
        t.begin(0x01)
        t.begin(0x01)
        t.end(0x01)
        XCTAssertTrue(t.isInFlight(0x01), "nested requests count")
        t.end(0x01)
        t.end(0x01)
        XCTAssertFalse(t.isInFlight(0x01))
        XCTAssertEqual(RecordFrameClassifier.classify(inFlight: t.isInFlight(0x01), waiterPending: false), .deviceNotice)
    }

    func testStartAndStopRegisterTheTransactionBeforeWriting() throws {
        let session = try String(contentsOf: try sourceDir().appendingPathComponent("CardSession.swift"), encoding: .utf8)
        let r = try XCTUnwrap(session.range(of: "func request(_ frame"))
        let body = String(session[r.lowerBound...].prefix(500))
        let begin = try XCTUnwrap(body.range(of: "requestsInFlight.begin"))
        let send = try XCTUnwrap(body.range(of: "try await send("))
        XCTAssertTrue(begin.lowerBound < send.lowerBound)
        let start = try XCTUnwrap(session.range(of: "func startRecording()"))
        XCTAssertTrue(String(session[start.lowerBound...].prefix(400)).contains("request(frame, reply: CardProtocol.opStartRecord"))
        let stop = try XCTUnwrap(session.range(of: "func stopRecording()"))
        XCTAssertTrue(String(session[stop.lowerBound...].prefix(500)).contains("reply: CardProtocol.opRecordControl"))
        XCTAssertTrue(session.contains("RecordFrameClassifier.classify"))
        XCTAssertTrue(session.contains("<- raw"))
    }

    // MARK: uncertain start

    private let t0 = Date(timeIntervalSinceReferenceDate: 500_000_000)
    private let utc = TimeZone(identifier: "UTC")!

    private func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.timeZone = utc
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f.string(from: d) + ".asr"
    }

    private func machineAfterAmbiguousStart() -> CallRecordingMachine {
        var m = CallRecordingMachine()
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 1, device: .idle), .start)
        m.startFailed(ambiguous: true)
        return m
    }

    func testACallEndingDuringAnUncertainStartStopsTheRecordingItStarted() {
        var m = machineAfterAmbiguousStart()
        XCTAssertNotNil(m.uncertainStart)
        XCTAssertTrue(m.needsDeviceState(enabled: true, released: false, activeCalls: 0), "the call ended: the card is read")
        let r = m.resolveUncertain(device: .recording, filename: nil, serial: "S1", limitSec: 3600, timeZone: utc)
        XCTAssertEqual(r, .adopted)
        XCTAssertEqual(m.app?.serial, "S1")
        XCTAssertNil(m.uncertainStart)
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 0, device: .recording), .stop)
    }

    func testAKnownNameThatMatchesTheStartIsAdopted() {
        var m = machineAfterAmbiguousStart()
        let started = m.uncertainStart!.startedAt
        let name = stamp(started.addingTimeInterval(2))
        XCTAssertEqual(m.resolveUncertain(device: .recording, filename: name, serial: "S1", limitSec: nil, timeZone: utc), .adopted)
    }

    func testARecordingThatWasAlreadyRunningIsNeverTouched() {
        var m = machineAfterAmbiguousStart()
        let started = m.uncertainStart!.startedAt
        let old = stamp(started.addingTimeInterval(-600))
        XCTAssertEqual(m.resolveUncertain(device: .recording, filename: old, serial: "S1", limitSec: nil, timeZone: utc), .cleared)
        XCTAssertNil(m.app)
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 0, device: .recording), .none)
    }

    func testAMachineNeverStartsOnARunningCardSoAUserRecordingLeavesNoUncertainty() {
        var m = CallRecordingMachine()
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 1, device: .recording), .none)
        XCTAssertNil(m.uncertainStart)
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 0, device: .recording), .none)
    }

    func testAnIdleCardOrAnExplicitRefusalClearsOrNeverCreatesUncertainty() {
        var m = machineAfterAmbiguousStart()
        XCTAssertEqual(m.resolveUncertain(device: .idle, filename: nil, serial: "S1", limitSec: nil), .cleared)
        XCTAssertNil(m.uncertainStart)
        var refused = CallRecordingMachine()
        _ = refused.decide(enabled: true, released: false, activeCalls: 1, device: .idle)
        refused.startFailed()
        XCTAssertNil(refused.uncertainStart)
        XCTAssertFalse(refused.needsDeviceState(enabled: true, released: false, activeCalls: 0))
    }

    func testTheLegacyEightHourShiftStillMatches() {
        let started = t0
        let shifted = stamp(started.addingTimeInterval(-8 * 3600 + 3))
        XCTAssertTrue(UncertainStartEvidence.nameMatches(filename: shifted, startedAt: started, timeZone: utc))
        XCTAssertFalse(UncertainStartEvidence.nameMatches(filename: stamp(started.addingTimeInterval(-3600)), startedAt: started, timeZone: utc))
        XCTAssertTrue(UncertainStartEvidence.nameMatches(filename: nil, startedAt: started, timeZone: utc), "no name proves nothing against it")
    }

    func testAFinishedCallDropsTheUncertainty() {
        var m = machineAfterAmbiguousStart()
        m.finished()
        XCTAssertNil(m.uncertainStart)
    }

    // MARK: heartbeat debounce

    func testStepperTapsAreCoalescedIntoTheLatestValueOneSecondAfterTheLastTap() {
        var d = SettingDebounce<UInt8>()
        XCTAssertNil(d.remaining(at: t0))
        d.change(5, at: t0)
        d.change(6, at: t0.addingTimeInterval(0.4))
        d.change(8, at: t0.addingTimeInterval(0.8))
        XCTAssertNil(d.takeIfDue(at: t0.addingTimeInterval(1.5)), "1 s after the first tap is not 1 s after the last")
        XCTAssertEqual(d.remaining(at: t0.addingTimeInterval(1.3)) ?? 0, 0.5, accuracy: 0.001)
        XCTAssertEqual(d.takeIfDue(at: t0.addingTimeInterval(1.8)), 8)
        XCTAssertNil(d.takeIfDue(at: t0.addingTimeInterval(5)), "applied once")
        XCTAssertFalse(d.isPending)
    }

    func testDebounceSurvivesAClockSetBackAndRetriesAreBounded() {
        var d = SettingDebounce<UInt8>()
        d.change(4, at: t0)
        XCTAssertEqual(d.remaining(at: t0.addingTimeInterval(-60)), 1.0)
        XCTAssertTrue(PushRetry.shouldRetry(attempt: 0))
        XCTAssertTrue(PushRetry.shouldRetry(attempt: 9))
        XCTAssertFalse(PushRetry.shouldRetry(attempt: 10))
    }

    func testCallPathReadsDoNotTriggerAFirmwareCheck() throws {
        let dir = try sourceDir()
        let controller = try String(contentsOf: dir.appendingPathComponent("SyncController.swift"), encoding: .utf8)
        XCTAssertTrue(controller.contains("guard !firmwareBusy, !callEvaluating, versionChanged else { return }"))
        let features = try String(contentsOf: dir.appendingPathComponent("SyncController+Features.swift"), encoding: .utf8)
        let r = try XCTUnwrap(features.range(of: "private func evaluateCallOnce() async {"))
        XCTAssertTrue(String(features[r.lowerBound...].prefix(200)).contains("callEvaluating = true"))
        let fw = try String(contentsOf: dir.appendingPathComponent("SyncController+Firmware.swift"), encoding: .utf8)
        XCTAssertFalse(fw.contains("every 6 hours"))
    }
}
