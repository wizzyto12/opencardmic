import XCTest
@testable import OpenCardMic

final class EfficiencyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testTheOnlyTimerIsTheHourlySafetyNet() {
        XCTAssertEqual(SyncSchedule.safetyNetInterval, 3600)
        XCTAssertNotEqual(SyncSchedule.safetyNetInterval, 180)
    }

    func testAConnectionReconcilesUnlessARunJustEnded() {
        XCTAssertTrue(SyncSchedule.reconcileDue(lastSyncEnd: nil, now: t0))
        XCTAssertFalse(SyncSchedule.reconcileDue(lastSyncEnd: t0.addingTimeInterval(-60), now: t0))
        XCTAssertTrue(SyncSchedule.reconcileDue(lastSyncEnd: t0.addingTimeInterval(-300), now: t0))
        XCTAssertTrue(SyncSchedule.reconcileDue(lastSyncEnd: t0.addingTimeInterval(100), now: t0), "a clock step back does not block it")
    }

    func testABackgroundRunWithNothingToUploadStaysOffTheNetwork() {
        XCTAssertFalse(ServerContactPolicy.checkUpFront(uploadsOnly: false, foreground: false, localFilesWaiting: false))
        XCTAssertTrue(ServerContactPolicy.checkUpFront(uploadsOnly: false, foreground: false, localFilesWaiting: true))
        XCTAssertTrue(ServerContactPolicy.checkUpFront(uploadsOnly: false, foreground: true, localFilesWaiting: false), "the banner")
        XCTAssertTrue(ServerContactPolicy.checkUpFront(uploadsOnly: true, foreground: false, localFilesWaiting: false))
        XCTAssertFalse(ServerContactPolicy.needsServer(cardFiles: 4, provenFiles: 4))
        XCTAssertTrue(ServerContactPolicy.needsServer(cardFiles: 4, provenFiles: 3))
        XCTAssertFalse(ServerContactPolicy.needsServer(cardFiles: 0, provenFiles: 0))
    }

    func testTheServerListIsReadAfterABackgroundRunOnlyWhenSomethingMoved() {
        XCTAssertFalse(ServerContactPolicy.refreshListAfterRun(foreground: false, downloaded: 0, uploaded: 0))
        XCTAssertTrue(ServerContactPolicy.refreshListAfterRun(foreground: false, downloaded: 1, uploaded: 0))
        XCTAssertTrue(ServerContactPolicy.refreshListAfterRun(foreground: false, downloaded: 0, uploaded: 2))
        XCTAssertTrue(ServerContactPolicy.refreshListAfterRun(foreground: true, downloaded: 0, uploaded: 0))
    }

    func testUploadsRetryWhenTheNetworkComesBack() {
        var p = NetworkRetryPolicy()
        XCTAssertFalse(p.update(satisfied: true, uploadsWaiting: true, at: t0), "the first report is not a change")
        XCTAssertFalse(p.update(satisfied: false, uploadsWaiting: true, at: t0.addingTimeInterval(10)))
        XCTAssertTrue(p.update(satisfied: true, uploadsWaiting: true, at: t0.addingTimeInterval(20)))
        XCTAssertFalse(p.update(satisfied: true, uploadsWaiting: true, at: t0.addingTimeInterval(25)), "still up: nothing new")
        _ = p.update(satisfied: false, uploadsWaiting: true, at: t0.addingTimeInterval(30))
        XCTAssertFalse(p.update(satisfied: true, uploadsWaiting: true, at: t0.addingTimeInterval(40)), "a flapping network is spaced")
        _ = p.update(satisfied: false, uploadsWaiting: true, at: t0.addingTimeInterval(50))
        XCTAssertTrue(p.update(satisfied: true, uploadsWaiting: true, at: t0.addingTimeInterval(100)))
    }

    func testNothingRetriesWhenNothingWaits() {
        var p = NetworkRetryPolicy()
        _ = p.update(satisfied: false, uploadsWaiting: false, at: t0)
        XCTAssertFalse(p.update(satisfied: true, uploadsWaiting: false, at: t0.addingTimeInterval(5)))
    }

    func testTheFirmwareServerIsAskedInTheBackgroundOnlyOnceADay() {
        XCTAssertFalse(FirmwarePolicy.mayCheck(trigger: .appeared, background: true))
        XCTAssertTrue(FirmwarePolicy.mayCheck(trigger: .appeared, background: false))
        XCTAssertTrue(FirmwarePolicy.mayCheck(trigger: .daily, background: true))
        XCTAssertTrue(FirmwarePolicy.mayCheck(trigger: .explicit, background: true))
        XCTAssertTrue(FirmwarePolicy.shouldCheck(lastAttempt: nil, now: t0, trigger: .daily))
        XCTAssertFalse(FirmwarePolicy.shouldCheck(lastAttempt: t0.addingTimeInterval(-3600 * 23), now: t0, trigger: .daily))
        XCTAssertTrue(FirmwarePolicy.shouldCheck(lastAttempt: t0.addingTimeInterval(-3600 * 24), now: t0, trigger: .daily))
    }

    func testHeartbeatDiagnosticsOnlyWhenBeatsAreMissing() {
        func read(_ last: Date?, method: Bool = true, declined: Bool = false, interval: Int = 11) -> Bool {
            return HeartbeatHealth.shouldReadDiagnostics(heartbeatMethod: method, declined: declined, intervalSeconds: interval,
                                                         lastBeat: last, now: t0)
        }
        XCTAssertFalse(read(t0.addingTimeInterval(-11)))
        XCTAssertFalse(read(t0.addingTimeInterval(-27)), "under 2.5 intervals")
        XCTAssertTrue(read(t0.addingTimeInterval(-28)))
        XCTAssertTrue(read(nil))
        XCTAssertFalse(read(nil, method: false), "no heartbeat method: no beats expected")
        XCTAssertFalse(read(nil, declined: true))
        XCTAssertFalse(read(nil, interval: 0))
    }

    func testLogsGoOutLessOftenInTheBackground() {
        XCTAssertEqual(LogShipping.loopInterval(background: false), 300)
        XCTAssertEqual(LogShipping.loopInterval(background: true), 1800)
        let early = t0.addingTimeInterval(600)
        XCTAssertTrue(LogShipping.shouldAttempt(enabled: true, configured: true, lastAttempt: t0, lastFailed: false, now: early, force: false,
                                                spacing: LogShipping.spacing(background: false)))
        XCTAssertFalse(LogShipping.shouldAttempt(enabled: true, configured: true, lastAttempt: t0, lastFailed: false, now: early, force: false,
                                                 spacing: LogShipping.spacing(background: true)))
        XCTAssertTrue(LogShipping.shouldAttempt(enabled: true, configured: true, lastAttempt: t0, lastFailed: false,
                                                now: t0.addingTimeInterval(1800), force: false, spacing: 1800))
        XCTAssertTrue(LogShipping.shouldAttempt(enabled: true, configured: true, lastAttempt: t0, lastFailed: false, now: early, force: true,
                                                spacing: 1800), "Send now ignores it")
    }

    func testBeatDetailOnlyAroundACallEventOrAGap() {
        var b = BeatSummary()
        b.noteBeat(missed: 0, at: t0)
        XCTAssertFalse(b.detailWanted(at: t0))
        b.noteBeat(missed: 3, at: t0.addingTimeInterval(30))
        XCTAssertTrue(b.detailWanted(at: t0.addingTimeInterval(31)))
        XCTAssertTrue(b.detailWanted(at: t0.addingTimeInterval(150)))
        XCTAssertFalse(b.detailWanted(at: t0.addingTimeInterval(151)))
        b.noteCallEvent(at: t0.addingTimeInterval(1000))
        XCTAssertTrue(b.detailWanted(at: t0.addingTimeInterval(1100)))
    }

    func testTheHourlyBeatSummary() {
        var b = BeatSummary()
        XCTAssertNil(b.line(at: t0))
        for i in 0..<10 { b.noteBeat(missed: i == 4 ? 2 : 0, at: t0.addingTimeInterval(Double(i) * 11)) }
        b.noteCallEvent(at: t0.addingTimeInterval(200))
        XCTAssertFalse(b.due(at: t0.addingTimeInterval(3599)))
        XCTAssertTrue(b.due(at: t0.addingTimeInterval(3600)))
        XCTAssertEqual(b.line(at: t0.addingTimeInterval(3600)), "Heartbeat, last 60 min: 10 beat(s), 1 gap(s) (2 missed), 1 call event(s)")
        XCTAssertNil(b.line(at: t0.addingTimeInterval(3601)), "the counters start over")
    }

    func testTheMeterLine() {
        var m = EnergyMeter()
        m.start(at: t0)
        m.noteWake(at: t0.addingTimeInterval(1), background: true, keepAlive: false, beat: true)
        m.noteWake(at: t0.addingTimeInterval(12), background: true, keepAlive: false, beat: true)
        m.tick(at: t0.addingTimeInterval(100), background: true, keepAlive: true)
        m.noteRequest(.sync)
        m.noteRequest(.sync)
        m.noteRequest(.logs)
        m.noteSyncRun()
        XCTAssertFalse(m.due(at: t0.addingTimeInterval(3599), foregroundReturn: false))
        XCTAssertTrue(m.due(at: t0.addingTimeInterval(3600), foregroundReturn: false))
        let line = m.line(at: t0.addingTimeInterval(3600), phoneBattery: 42, phoneCharging: true, cardBattery: 63, method: "heartbeat 11 s")
        XCTAssertEqual(line, "Meter: background awake 111 s, 2 wake(s), 2 beat(s), network [sync 2, list 0, upload 0, logs 1, firmware 0], "
            + "1 sync run(s), phone 42% charging, card 63%, heartbeat 11 s")
        XCTAssertFalse(m.due(at: t0.addingTimeInterval(3700), foregroundReturn: false))
    }

    func testTheMeterWritesOnForegroundReturnButNotMoreThanOncePerMinute() {
        var m = EnergyMeter()
        m.start(at: t0)
        XCTAssertTrue(m.due(at: t0.addingTimeInterval(10), foregroundReturn: true))
        _ = m.line(at: t0.addingTimeInterval(10), phoneBattery: nil, phoneCharging: false, cardBattery: nil, method: "x")
        XCTAssertFalse(m.due(at: t0.addingTimeInterval(40), foregroundReturn: true))
        XCTAssertTrue(m.due(at: t0.addingTimeInterval(70), foregroundReturn: true))
    }

    func testStatusReadsAreFiveMinutesApartAndStorageOnlyOnEvents() {
        XCTAssertEqual(StatusPolicy.interval, 300)
        XCTAssertFalse(StatusPolicy.readDue(last: t0.addingTimeInterval(-60), now: t0))
        XCTAssertTrue(StatusPolicy.readDue(last: t0.addingTimeInterval(-300), now: t0))
        let recent = t0.addingTimeInterval(-3000)
        XCTAssertFalse(StatusPolicy.shouldReadStorage(lastStorage: recent, recordingEnded: false, afterConnect: false, now: t0))
        XCTAssertTrue(StatusPolicy.shouldReadStorage(lastStorage: recent, recordingEnded: true, afterConnect: false, now: t0))
        XCTAssertTrue(StatusPolicy.shouldReadStorage(lastStorage: recent, recordingEnded: false, afterConnect: true, now: t0))
    }
}
