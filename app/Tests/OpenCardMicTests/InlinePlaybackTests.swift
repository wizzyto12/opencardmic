import XCTest
@testable import OpenCardMic

final class InlinePlaybackTests: XCTestCase {
    func testTapStartsLoadingThenPlaysThenPausesAndResumes() {
        var s = InlinePlaybackState()
        XCTAssertEqual(s.phase(for: "a"), .idle)
        XCTAssertEqual(s.tap("a"), .load("a"))
        XCTAssertEqual(s.phase(for: "a"), .loading)
        s.loaded("a")
        XCTAssertEqual(s.phase(for: "a"), .playing)
        XCTAssertEqual(s.tap("a"), .pause)
        XCTAssertEqual(s.phase(for: "a"), .paused)
        XCTAssertEqual(s.tap("a"), .resume)
        XCTAssertEqual(s.phase(for: "a"), .playing)
    }

    func testOnlyOneRowAtATime() {
        var s = InlinePlaybackState()
        _ = s.tap("a")
        s.loaded("a")
        s.progress(position: 5, duration: 10)
        XCTAssertEqual(s.fraction(for: "a"), 0.5)
        XCTAssertEqual(s.tap("b"), .load("b"))
        XCTAssertEqual(s.phase(for: "a"), .idle)
        XCTAssertEqual(s.fraction(for: "a"), 0)
        XCTAssertEqual(s.phase(for: "b"), .loading)
        s.loaded("a")
        XCTAssertEqual(s.phase(for: "b"), .loading)
    }

    func testTapWhileLoadingCancels() {
        var s = InlinePlaybackState()
        _ = s.tap("a")
        XCTAssertEqual(s.tap("a"), .cancelLoad)
        XCTAssertEqual(s.phase(for: "a"), .idle)
    }

    func testFailureAndRetry() {
        var s = InlinePlaybackState()
        _ = s.tap("a")
        s.failed("a")
        XCTAssertEqual(s.phase(for: "a"), .failed)
        XCTAssertEqual(s.tap("a"), .load("a"))
        XCTAssertEqual(s.phase(for: "a"), .loading)
        s.failed("other")
        XCTAssertEqual(s.phase(for: "a"), .loading)
    }

    func testFinishAndInterruption() {
        var s = InlinePlaybackState()
        _ = s.tap("a")
        s.loaded("a")
        s.interrupted()
        XCTAssertEqual(s.phase(for: "a"), .paused)
        s.progress(position: 9, duration: 10)
        XCTAssertEqual(s.fraction(for: "a"), 0.9, accuracy: 1e-9)
        s.finished()
        XCTAssertEqual(s, InlinePlaybackState())
    }

    func testProgressClamps() {
        XCTAssertEqual(PlaybackMath.fraction(position: 12, duration: 10), 1)
        XCTAssertEqual(PlaybackMath.fraction(position: -1, duration: 10), 0)
        XCTAssertEqual(PlaybackMath.fraction(position: 1, duration: 0), 0)
        XCTAssertEqual(PlaybackMath.fraction(position: .nan, duration: 10), 0)
    }

    func testProgressIgnoredWhileLoading() {
        var s = InlinePlaybackState()
        _ = s.tap("a")
        s.progress(position: 5, duration: 10)
        XCTAssertEqual(s.fraction(for: "a"), 0)
    }

    func testPlayableOnlyWhenOnServerWithServerName() {
        XCTAssertTrue(InlinePlaybackRules.isPlayable(state: .uploaded, name: "20261201_091200.asr"))
        XCTAssertTrue(InlinePlaybackRules.isPlayable(state: .onServer, name: "20261201_091200.asr"))
        XCTAssertFalse(InlinePlaybackRules.isPlayable(state: .pendingUpload, name: "20261201_091200.asr"))
        XCTAssertFalse(InlinePlaybackRules.isPlayable(state: .waiting, name: "20261201_091200.asr"))
        XCTAssertFalse(InlinePlaybackRules.isPlayable(state: .uploaded, name: "notes.asr"))
        XCTAssertFalse(InlinePlaybackRules.isPlayable(state: .uploaded, name: "20261201_091200.wav"))
        XCTAssertFalse(InlinePlaybackRules.isPlayable(state: .uploaded, name: "../20261201_091200.asr"))
    }

    func testAudioURL() {
        XCTAssertEqual(InlinePlaybackRules.audioURL(base: "http://h:1/", name: "20261201_091200.asr")?.absoluteString,
                       "http://h:1/v1/phone/recordings/by-name/20261201_091200.asr/audio")
        XCTAssertNil(InlinePlaybackRules.audioURL(base: "http://h:1", name: "x/../y.asr"))
        XCTAssertEqual(InlinePlaybackRules.cacheFileName(for: "20261201_091200.asr"), "20261201_091200.caf")
    }

    func testCacheRemovalsKeepNewest() {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        let files = [("a.caf", t), ("b.caf", t.addingTimeInterval(10)), ("c.caf", t.addingTimeInterval(20)),
                     ("d.caf", t.addingTimeInterval(30)), ("e.caf", t.addingTimeInterval(5))]
        XCTAssertEqual(InlinePlaybackRules.cacheRemovals(files, keep: 3).sorted(), ["a.caf", "e.caf"])
        XCTAssertEqual(InlinePlaybackRules.cacheRemovals(files, keep: 10), [])
        XCTAssertEqual(InlinePlaybackRules.cacheRemovals(files, keep: 0).count, 5)
    }
}
