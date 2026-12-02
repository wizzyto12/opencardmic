import XCTest
@testable import OpenCardMic

final class CallMetadataTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testIncomingCallTrackedUntilItEnds() {
        var t = CallTracker()
        XCTAssertNil(t.observe([], now: t0))
        XCTAssertNil(t.observe([CountedCall(id: "a", outgoing: false)], now: t0.addingTimeInterval(5)))
        XCTAssertEqual(t.current?.direction, .incoming)
        XCTAssertEqual(t.current?.callStartedAt, t0.addingTimeInterval(5))
        let done = t.observe([], now: t0.addingTimeInterval(125))
        XCTAssertEqual(done?.callEndedAt, t0.addingTimeInterval(125))
        XCTAssertEqual(done?.durationSec, 120)
        XCTAssertEqual(done?.calls, 1)
        XCTAssertNil(t.current)
    }

    func testIncomingAnsweredWhileRinging() {
        var t = CallTracker()
        _ = t.observe([CountedCall(id: "a", outgoing: false)], now: t0)
        XCTAssertEqual(t.current?.answered, false)
        _ = t.observe([CountedCall(id: "a", outgoing: false, connected: true)], now: t0.addingTimeInterval(5))
        let done = t.observe([], now: t0.addingTimeInterval(60))
        XCTAssertEqual(done?.answered, true)
    }

    func testConnectedOnlyDeliveredAtTheEnd() {
        var t = CallTracker()
        _ = t.observe([CountedCall(id: "a", outgoing: false)], now: t0)
        let done = t.observe([], connectedSignal: true, now: t0.addingTimeInterval(43))
        XCTAssertEqual(done?.answered, true)
    }

    func testMissedAndDeclinedIncomingStayUnanswered() {
        var t = CallTracker()
        _ = t.observe([CountedCall(id: "a", outgoing: false)], now: t0)
        let done = t.observe([], now: t0.addingTimeInterval(20))
        XCTAssertEqual(done?.answered, false)
        XCTAssertEqual(done?.direction, .incoming)
    }

    func testOutgoingNeverConnectedIsAnswered() {
        var t = CallTracker()
        _ = t.observe([CountedCall(id: "o", outgoing: true)], now: t0)
        XCTAssertEqual(t.current?.answered, true)
        XCTAssertEqual(t.observe([], now: t0.addingTimeInterval(9))?.answered, true)
    }

    func testMissedThenAnsweredOverlapIsAnswered() {
        var t = CallTracker()
        _ = t.observe([CountedCall(id: "a", outgoing: false)], now: t0)
        _ = t.observe([CountedCall(id: "a", outgoing: false), CountedCall(id: "b", outgoing: false)], now: t0.addingTimeInterval(5))
        _ = t.observe([CountedCall(id: "b", outgoing: false, connected: true)], now: t0.addingTimeInterval(10))
        XCTAssertEqual(t.observe([], now: t0.addingTimeInterval(30))?.answered, true)
    }

    func testOldPersistedInfoDecodesAsAnswered() throws {
        let json = #"{"direction":"incoming","callStartedAt":0,"calls":1}"#
        let info = try JSONDecoder().decode(CallInfo.self, from: Data(json.utf8))
        XCTAssertTrue(info.answered)
        XCTAssertNil(info.callEndedAt)
    }

    func testHeaderOmitsAnsweredAndStaysV1() throws {
        let info = CallInfo(direction: .incoming, callStartedAt: t0, callEndedAt: t0.addingTimeInterval(5), calls: 1, answered: false)
        XCTAssertFalse(try XCTUnwrap(info.headerValue()).contains("answered"))
    }

    func testOutgoingCallCountsFromDialing() {
        var t = CallTracker()
        _ = t.observe([CountedCall(id: "o", outgoing: true)], now: t0)
        XCTAssertEqual(t.current?.direction, .outgoing)
    }

    func testOverlappingCallsAreCountedOnceEach() {
        var t = CallTracker()
        _ = t.observe([CountedCall(id: "a", outgoing: false)], now: t0)
        _ = t.observe([CountedCall(id: "a", outgoing: false)], now: t0.addingTimeInterval(1))
        _ = t.observe([CountedCall(id: "a", outgoing: false), CountedCall(id: "b", outgoing: true)], now: t0.addingTimeInterval(2))
        _ = t.observe([CountedCall(id: "b", outgoing: true)], now: t0.addingTimeInterval(3))
        let done = t.observe([], now: t0.addingTimeInterval(10))
        XCTAssertEqual(done?.calls, 2)
        XCTAssertEqual(done?.direction, .incoming)
    }

    func testRestoreDoesNotRecountCallsAlreadyRunning() {
        var t = CallTracker()
        let info = CallInfo(direction: .outgoing, callStartedAt: t0, callEndedAt: nil, calls: 1)
        t.restore(info)
        _ = t.observe([CountedCall(id: "o", outgoing: true)], now: t0.addingTimeInterval(30))
        XCTAssertEqual(t.current?.calls, 1)
        XCTAssertEqual(t.current?.callStartedAt, t0)
        let done = t.observe([], now: t0.addingTimeInterval(60))
        XCTAssertEqual(done?.durationSec, 60)
    }

    func testRestoreIgnoresAnEndedEpisode() {
        var t = CallTracker()
        t.restore(CallInfo(direction: .incoming, callStartedAt: t0, callEndedAt: t0.addingTimeInterval(1)))
        XCTAssertNil(t.current)
    }

    func testHeaderJSONHasExactKeysAndUTCDates() throws {
        let info = CallInfo(direction: .outgoing, callStartedAt: Date(timeIntervalSince1970: 1_796_119_200),
                            callEndedAt: Date(timeIntervalSince1970: 1_796_119_323), calls: 1)
        let h = try XCTUnwrap(info.headerValue())
        XCTAssertEqual(h, "{\"call_ended_at\":\"2026-12-01T10:02:03Z\",\"call_started_at\":\"2026-12-01T10:00:00Z\","
            + "\"calls\":1,\"direction\":\"outgoing\",\"duration_sec\":123,\"trigger\":\"call\",\"v\":1}")
    }

    func testHeaderNeedsAnEndedCall() {
        XCTAssertNil(CallInfo(direction: .incoming, callStartedAt: t0).headerValue())
    }

    func testMachineKeepsAnEndedEpisode() {
        var m = CallRecordingMachine()
        m.started(serial: "S", filename: "f", at: t0)
        let ended = CallInfo(direction: .incoming, callStartedAt: t0, callEndedAt: t0.addingTimeInterval(9))
        m.attachCall(ended)
        m.attachCall(CallInfo(direction: .outgoing, callStartedAt: t0.addingTimeInterval(10)))
        XCTAssertEqual(m.app?.call, ended)
    }

    func testAppRecordingWithoutCallStillDecodes() throws {
        let json = "{\"serial\":\"S\",\"startedAt\":0}".data(using: .utf8)!
        let app = try JSONDecoder().decode(AppRecording.self, from: json)
        XCTAssertNil(app.call)
    }

    func testPendingMapLifecycle() throws {
        var s = CallMetaStore()
        let info = CallInfo(direction: .incoming, callStartedAt: t0, callEndedAt: t0.addingTimeInterval(5))
        s.add(key: "S/a.asr", info: info, now: t0)
        let back = try JSONDecoder().decode(CallMetaStore.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back.info(for: "S/a.asr"), info)
        XCTAssertNil(back.info(for: "S/b.asr"))
        var old = back
        old.prune(now: t0.addingTimeInterval(CallMetaStore.maxAge + 1))
        XCTAssertNil(old.info(for: "S/a.asr"))
        var gone = back
        gone.remove(key: "S/a.asr")
        XCTAssertNil(gone.info(for: "S/a.asr"))
    }

    func testPendingMapIsBounded() {
        var s = CallMetaStore()
        let info = CallInfo(direction: .incoming, callStartedAt: t0, callEndedAt: t0)
        for i in 0..<(CallMetaStore.maxCount + 20) {
            s.add(key: "S/\(i)", info: info, now: t0.addingTimeInterval(Double(i)))
        }
        XCTAssertEqual(s.entries.count, CallMetaStore.maxCount)
        XCTAssertNil(s.info(for: "S/0"))
        XCTAssertNotNil(s.info(for: "S/\(CallMetaStore.maxCount + 19)"))
    }
}
