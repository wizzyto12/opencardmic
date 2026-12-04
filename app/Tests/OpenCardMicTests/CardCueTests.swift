import XCTest
@testable import OpenCardMic

final class CardCueTests: XCTestCase {
    private let allCaps = DeviceCaps(version: 1, bits: 0x0F, maxVib: 8, maxLedDur: 150)

    private func frames(_ cue: CardCue, knowledge: LockKnowledge = .lockCapable, open: Bool = true,
                        caps: DeviceCaps? = nil, recording: Bool = false) -> [[UInt8]] {
        return CardCuePolicy.frames(cue, knowledge: knowledge, linkOpen: open, caps: caps ?? allCaps, recording: recording)
    }

    func testCueFramesAreExact() {
        XCTAssertEqual(frames(.pairingSucceeded), [[0xB2, 1, 0, 3], [0xB1, 2]])
        XCTAssertEqual(frames(.recordingStopped), [[0xB2, 2, 2, 4]])
        XCTAssertEqual(frames(.syncFinished), [[0xB2, 4, 2, 6]])
        XCTAssertEqual(frames(.updateSucceeded), [[0xB2, 1, 2, 6], [0xB1, 2]])
        XCTAssertEqual(frames(.updateFailed), [[0xB2, 0, 2, 6], [0xB1, 1]])
        XCTAssertEqual(frames(.find), [[0xB2, 3, 2, 50], [0xB1, 2]])
        XCTAssertEqual(frames(.cancelFind), [[0xB2, 4, 0, 0], [0xB1, 0]])
    }

    func testEveryCueFrameIsAllowedByTheProtocolAllowlist() throws {
        let cues: [CardCue] = [.pairingSucceeded, .recordingStopped, .syncFinished, .updateSucceeded, .updateFailed, .find, .cancelFind]
        for cue in cues {
            for step in cue.steps { XCTAssertNoThrow(try CardProtocol.validate(step.frame), "\(cue)") }
        }
        XCTAssertNoThrow(try CardProtocol.validate(CardCue.buzz(.custom, ms: 500).frame))
        XCTAssertEqual(CardCue.buzz(.custom, ms: 500).frame, [0xB1, 3, 0x01, 0xF4])
    }

    func testAllowlistRejectsBadCueFrames() {
        for bad: [UInt8] in [[0xB1], [0xB1, 4], [0xB1, 2, 0], [0xB1, 3], [0xB1, 3, 0, 199], [0xB1, 3, 0x03, 0x21],
                             [0xB2], [0xB2, 6, 0, 1], [0xB2, 0, 3, 1], [0xB2, 0, 0, 151], [0xB2, 0, 0]] {
            XCTAssertThrowsError(try CardProtocol.validate(bad), "\(bad)")
        }
    }

    func testStockUnknownAndClosedLinksGetNothing() {
        XCTAssertEqual(frames(.syncFinished, knowledge: .stock), [])
        XCTAssertEqual(frames(.syncFinished, knowledge: .unknown), [])
        XCTAssertEqual(frames(.syncFinished, open: false), [])
        XCTAssertEqual(CardCuePolicy.frames(.syncFinished, knowledge: .lockCapable, linkOpen: true, caps: nil, recording: false), [])
    }

    func testCapabilityBitsGateEachFrame() {
        let ledOnly = DeviceCaps(version: 1, bits: 0x04, maxVib: 0, maxLedDur: 150)
        let vibOnly = DeviceCaps(version: 1, bits: 0x02, maxVib: 8, maxLedDur: 0)
        let flagOnly = DeviceCaps(version: 1, bits: 0x01, maxVib: 0, maxLedDur: 0)
        XCTAssertEqual(frames(.pairingSucceeded, caps: ledOnly), [[0xB2, 1, 0, 3]])
        XCTAssertEqual(frames(.pairingSucceeded, caps: vibOnly), [[0xB1, 2]])
        XCTAssertEqual(frames(.pairingSucceeded, caps: flagOnly), [])
    }

    func testRecordingNeverGetsTheLed() {
        XCTAssertEqual(frames(.syncFinished, recording: true), [])
        XCTAssertEqual(frames(.find, recording: true), [[0xB1, 2]])
        XCTAssertEqual(frames(.cancelFind, recording: true), [[0xB1, 0]])
        XCTAssertEqual(frames(.updateFailed, recording: true), [[0xB1, 1]])
        for cue in [CardCue.pairingSucceeded, .recordingStopped, .syncFinished, .updateSucceeded, .updateFailed, .find, .cancelFind] {
            XCTAssertFalse(frames(cue, recording: true).contains { $0[0] == 0xB2 }, "\(cue)")
        }
    }

    func testFindAvailability() {
        let noLed = DeviceCaps(version: 1, bits: 0x03, maxVib: 8, maxLedDur: 0)
        XCTAssertTrue(CardCuePolicy.findAvailable(knowledge: .lockCapable, linkOpen: true, caps: allCaps, recording: false))
        XCTAssertTrue(CardCuePolicy.findAvailable(knowledge: .lockCapable, linkOpen: true, caps: allCaps, recording: true))
        XCTAssertFalse(CardCuePolicy.findAvailable(knowledge: .lockCapable, linkOpen: true, caps: noLed, recording: false))
        XCTAssertFalse(CardCuePolicy.findAvailable(knowledge: .lockCapable, linkOpen: false, caps: allCaps, recording: false))
        XCTAssertFalse(CardCuePolicy.findAvailable(knowledge: .stock, linkOpen: true, caps: allCaps, recording: false))
        XCTAssertFalse(CardCuePolicy.findAvailable(knowledge: .lockCapable, linkOpen: true, caps: nil, recording: false))
    }

    func testSyncCueRule() {
        XCTAssertTrue(CardCuePolicy.syncCueWanted(downloaded: 1, userInitiated: false))
        XCTAssertTrue(CardCuePolicy.syncCueWanted(downloaded: 0, userInitiated: true))
        XCTAssertFalse(CardCuePolicy.syncCueWanted(downloaded: 0, userInitiated: false))
    }

    func testReplyParsing() {
        XCTAssertEqual(CardCueReply.parseVibrate([2, 1]), .started)
        XCTAssertEqual(CardCueReply.parseVibrate([2, 0]), .badArguments)
        XCTAssertEqual(CardCueReply.parseVibrate([2, 2]), .busy)
        XCTAssertEqual(CardCueReply.parseVibrate([2, 3]), .refused)
        XCTAssertEqual(CardCueReply.parseVibrate([2, 9]), .unknown(9))
        XCTAssertEqual(CardCueReply.parseVibrate([2]), .none)
        XCTAssertEqual(CardCueReply.parseVibrate(nil), .none)
        XCTAssertEqual(CardCueReply.parseLed([1]), .started)
        XCTAssertEqual(CardCueReply.parseLed([0]), .badArguments)
        XCTAssertEqual(CardCueReply.parseLed([2]), .refused)
        XCTAssertEqual(CardCueReply.parseLed([]), .none)
        XCTAssertEqual(CardCueReply.parse(op: 0xB2, payload: [1]), .started)
        XCTAssertEqual(CardCueReply.parse(op: 0xB1, payload: [1, 2]), .busy)
    }

    func testAppHapticsGate() {
        XCTAssertTrue(AppHaptics.shouldEmit(enabled: true, phase: .active))
        XCTAssertFalse(AppHaptics.shouldEmit(enabled: false, phase: .active))
        XCTAssertFalse(AppHaptics.shouldEmit(enabled: true, phase: .inactive))
        XCTAssertFalse(AppHaptics.shouldEmit(enabled: true, phase: .background))
    }

    func testPressTickOnlyWhenTheCountGrows() {
        XCTAssertTrue(AppHaptics.pressIncreased(previous: nil, now: 1))
        XCTAssertFalse(AppHaptics.pressIncreased(previous: nil, now: 0))
        XCTAssertTrue(AppHaptics.pressIncreased(previous: 1, now: 2))
        XCTAssertFalse(AppHaptics.pressIncreased(previous: 2, now: 2))
        XCTAssertFalse(AppHaptics.pressIncreased(previous: 4, now: 0))
    }
}
