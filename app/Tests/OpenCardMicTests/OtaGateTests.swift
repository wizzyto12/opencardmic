import XCTest
@testable import OpenCardMic

final class OtaGateTests: XCTestCase {
    private func caps(_ cue: UInt8?) -> DeviceCaps {
        return DeviceCaps(version: 1, bits: 0xFF, maxVib: 4, maxLedDur: 150, flagMask: 5, cueMask: cue)
    }

    func testBit3ParsesFromTheSevenByteReply() {
        let s9w = DeviceCaps.parse([0x01, 0xFF, 0x04, 0x96, 0x05, 0x0F])
        XCTAssertEqual(s9w?.otaGate, true)
        XCTAssertEqual(DeviceCaps.parse([0x01, 0xFF, 0x04, 0x96, 0x05, 0x07])?.otaGate, false)
        XCTAssertEqual(DeviceCaps.parse([0x01, 0xFF, 0x04, 0x96, 0x05])?.otaGate, false)
        XCTAssertEqual(DeviceCaps.parse([0x01, 0xFF, 0x04, 0x96])?.otaGate, false)
        XCTAssertEqual(DeviceCaps.parse([0x01, 0xFF, 0x04, 0x96, 0x05, 0x08])?.otaGate, true)
    }

    func testRefusalIsOnlyTheSelectorAndZero() {
        XCTAssertTrue(OtaTriggerReply.isRefusal(payload: [0x02, 0x00], selector: 0x02))
        XCTAssertTrue(OtaTriggerReply.isRefusal(payload: [0x01, 0x00], selector: 0x01))
        XCTAssertFalse(OtaTriggerReply.isRefusal(payload: [0x02, 0x01], selector: 0x02))
        XCTAssertFalse(OtaTriggerReply.isRefusal(payload: [0x01, 0x00], selector: 0x02))
        XCTAssertFalse(OtaTriggerReply.isRefusal(payload: [0x02], selector: 0x02))
        XCTAssertFalse(OtaTriggerReply.isRefusal(payload: nil, selector: 0x02))
    }

    func testARefusedTriggerRedoesTheTransferOnceThenFails() {
        XCTAssertEqual(OtaRefusalPolicy.decide(redosDone: 0), .redoTransfer)
        XCTAssertEqual(OtaRefusalPolicy.decide(redosDone: 1), .fail)
        XCTAssertEqual(OtaRefusalPolicy.decide(redosDone: 5), .fail)
    }

    func testE6IsAskedTwiceWithAShortPauseBeforeAPartIsRedone() {
        XCTAssertEqual(OtaRefusalPolicy.triggerSends, 2)
        XCTAssertEqual(OtaRefusalPolicy.resendPause, 0.3, accuracy: 0.001)
    }

    func testInstallerNeverResendsE6WithoutAFreshTransfer() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let candidates = [here.appendingPathComponent("../../Sources/OpenCardMic"), here.appendingPathComponent("../../../app/Sources/OpenCardMic")]
        guard let dir = candidates.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("FirmwareInstaller.swift").path) }) else { throw XCTSkip("source not found") }
        let installer = try String(contentsOf: dir.appendingPathComponent("FirmwareInstaller.swift"), encoding: .utf8)
        XCTAssertEqual(installer.components(separatedBy: "otaTrigger(").count - 1, 1)
        let refusal = try XCTUnwrap(installer.range(of: "if outcome == .refused"))
        XCTAssertTrue(String(installer[refusal.lowerBound...].prefix(900)).contains("continue"), "a refusal goes back to the transfer loop")
    }

    func testCleanupFlagSurvivesARelaunchAndClears() {
        let suite = "ota.test.\(UUID().uuidString)"
        let d1 = UserDefaults(suiteName: suite)!
        XCTAssertFalse(OtaCleanupFlags(defaults: d1).isSet(serial: "A1"))
        OtaCleanupFlags(defaults: d1).set(serial: "A1")
        let d2 = UserDefaults(suiteName: suite)!
        XCTAssertTrue(OtaCleanupFlags(defaults: d2).isSet(serial: "A1"))
        XCTAssertFalse(OtaCleanupFlags(defaults: d2).isSet(serial: "B2"), "per serial")
        OtaCleanupFlags(defaults: d2).clear(serial: "A1")
        XCTAssertFalse(OtaCleanupFlags(defaults: UserDefaults(suiteName: suite)!).isSet(serial: "A1"))
        d1.removePersistentDomain(forName: suite)
    }

    func testCleanupRunsOnlyForTheFlagTheGateAndOncePerLink() {
        let gate = caps(0x08)
        XCTAssertTrue(OtaCleanupPolicy.shouldRunOnConnect(flagSet: true, knowledge: .lockCapable, caps: gate, doneThisLink: false))
        XCTAssertFalse(OtaCleanupPolicy.shouldRunOnConnect(flagSet: false, knowledge: .lockCapable, caps: gate, doneThisLink: false))
        XCTAssertFalse(OtaCleanupPolicy.shouldRunOnConnect(flagSet: true, knowledge: .lockCapable, caps: gate, doneThisLink: true))
        XCTAssertFalse(OtaCleanupPolicy.shouldRunOnConnect(flagSet: true, knowledge: .lockCapable, caps: caps(0x07), doneThisLink: false))
        XCTAssertFalse(OtaCleanupPolicy.shouldRunOnConnect(flagSet: true, knowledge: .lockCapable, caps: caps(nil), doneThisLink: false))
        XCTAssertFalse(OtaCleanupPolicy.shouldRunOnConnect(flagSet: true, knowledge: .stock, caps: gate, doneThisLink: false))
        XCTAssertFalse(OtaCleanupPolicy.shouldRunOnConnect(flagSet: true, knowledge: .lockCapable, caps: nil, doneThisLink: false))
        XCTAssertTrue(OtaCleanupPolicy.shouldMarkTransfer(knowledge: .lockCapable, caps: gate))
        XCTAssertFalse(OtaCleanupPolicy.shouldMarkTransfer(knowledge: .lockCapable, caps: caps(0x07)))
    }

    private final class Counter { var applies = 0; var cleanups = 0 }

    func testB4RefusedWithStatus02CleansUpAndAsksOnce() async {
        let c = Counter()
        let retry = B4CleanupRetry(gate: true, cleanupAlreadyDone: false,
                                   apply: { c.applies += 1; return c.applies == 1 ? .otaPending : .confirmed(7) },
                                   cleanup: { c.cleanups += 1 })
        let outcome = await retry.run()
        XCTAssertEqual(outcome, .confirmed(7))
        XCTAssertEqual(c.applies, 2)
        XCTAssertEqual(c.cleanups, 1)
    }

    func testB4RetryIsBoundedAndGated() async {
        let still = Counter()
        let r1 = await B4CleanupRetry(gate: true, cleanupAlreadyDone: false,
                                      apply: { still.applies += 1; return .otaPending }, cleanup: { still.cleanups += 1 }).run()
        XCTAssertEqual(r1, .otaPending)
        XCTAssertEqual(still.applies, 2, "one retry only")
        XCTAssertEqual(still.cleanups, 1)

        let noGate = Counter()
        _ = await B4CleanupRetry(gate: false, cleanupAlreadyDone: false,
                                 apply: { noGate.applies += 1; return .otaPending }, cleanup: { noGate.cleanups += 1 }).run()
        XCTAssertEqual(noGate.applies, 1)
        XCTAssertEqual(noGate.cleanups, 0)

        let done = Counter()
        _ = await B4CleanupRetry(gate: true, cleanupAlreadyDone: true,
                                 apply: { done.applies += 1; return .otaPending }, cleanup: { done.cleanups += 1 }).run()
        XCTAssertEqual(done.applies, 1)
        XCTAssertEqual(done.cleanups, 0)

        let ok = Counter()
        _ = await B4CleanupRetry(gate: true, cleanupAlreadyDone: false,
                                 apply: { ok.applies += 1; return .confirmed(5) }, cleanup: { ok.cleanups += 1 }).run()
        XCTAssertEqual(ok.applies, 1)
        XCTAssertEqual(ok.cleanups, 0)
    }

    func testB8PageThreeParsesTheS9xLayout() {
        let payload: [UInt8] = [0x02, 0x03, 1, 2, 3, 4, 2, 5, 6, 7, 8, 1, 2, 1] + [UInt8](repeating: 0, count: 5)
        let o = CardDiagPages.parseOta(payload)
        XCTAssertEqual(o, CardDiagPages.Ota(gen: 1, target: 2, req: 3, done: 4, verdict: 2, verdictGen: 5, verdictTarget: 6,
                                            e6Record: 7, attempt: 8, applyCommitted: true, phase: 2, fileOpen: true))
        let line = CardDiagPages.otaLine(o!, reason: "x")
        XCTAssertTrue(line.contains("verdict=2 (ok)"))
        XCTAssertTrue(line.contains("phase=2 (final)"))
        XCTAssertNotNil(CardDiagPages.parseOta(Array(payload.prefix(14))), "exactly the 14 payload bytes")
        XCTAssertNotNil(CardDiagPages.parseOta(payload + [9, 9]), "longer replies are tolerated")
        XCTAssertNil(CardDiagPages.parseOta(Array(payload.prefix(13))))
        XCTAssertNil(CardDiagPages.parseOta([0x02, 0x02] + [UInt8](repeating: 0, count: 17)))
        XCTAssertEqual(CardDiagPages.verdictName(3), "bad")
        XCTAssertEqual(CardDiagPages.parse([0x02, 0x04, 0xFF]), .unknown(page: 4))
        XCTAssertNoThrow(try CardProtocol.validate([0xB8, 3]))
        XCTAssertThrowsError(try CardProtocol.validate([0xB8, 4]))
    }

    func testBusyPrepareIsRetriedFiveTimesAtOneSecond() {
        for done in 0..<5 { XCTAssertTrue(OtaPrepareBusyPolicy.shouldRetry(code: 0x00, retriesDone: done)) }
        XCTAssertFalse(OtaPrepareBusyPolicy.shouldRetry(code: 0x00, retriesDone: 5))
        XCTAssertFalse(OtaPrepareBusyPolicy.shouldRetry(code: 0x04, retriesDone: 0), "only f6 00 means busy")
        XCTAssertFalse(OtaPrepareBusyPolicy.shouldRetry(code: 0xFF, retriesDone: 0))
        XCTAssertEqual(OtaPrepareBusyPolicy.pauseNanoseconds, 1_000_000_000)
        XCTAssertEqual(FirmwareReply.parse([0x00]), .notReady(0x00))
    }

    private func pending(_ phase: FirmwarePhase, doneParts: Int) -> PendingInstall {
        var p = PendingInstall(releaseId: "r", toVersion: FirmwareVersion(major: 99, minor: 29, patch: 41), serial: "S1", phase: phase,
                               startedAt: Date(timeIntervalSinceReferenceDate: 1000), doneParts: doneParts, totalParts: 1)
        if phase == .restarting { p.restartedAt = Date(timeIntervalSinceReferenceDate: 1000) }
        return p
    }

    func testRefusedE6RollsTheMarkerBackToARetryableFailure() {
        let m = OtaLifecycle.marker(after: .refused, partIndex: 0)
        XCTAssertEqual(m.phase, .installing)
        XCTAssertEqual(m.doneParts, 0)
        XCTAssertTrue(FirmwareContinuation.failureIsSafe(pendingPhase: m.phase), "the failure may offer Try again")
        XCTAssertFalse(PendingInstallResolver.keepsRecordAfterRun(succeeded: false, phase: m.phase), "the record is dropped")
    }

    func testAcceptedE6KeepsRestartingAndEndsInVerifyingUntilTheVersionIsRead() {
        let m = OtaLifecycle.marker(after: .applying, partIndex: 0)
        XCTAssertEqual(m.phase, .restarting)
        XCTAssertEqual(m.doneParts, 1)
        XCTAssertFalse(FirmwareContinuation.failureIsSafe(pendingPhase: m.phase), "unknown outcome: verifying, no retry")
        XCTAssertTrue(PendingInstallResolver.keepsRecordAfterRun(succeeded: false, phase: m.phase))
        let p = pending(m.phase, doneParts: m.doneParts)
        let now = Date(timeIntervalSinceReferenceDate: 1060)
        let old = FirmwareVersion(major: 99, minor: 29, patch: 40)
        XCTAssertNil(PendingInstallResolver.resolve(p, serial: "S1", deviceVersion: old, now: now), "within the grace: still verifying")
        XCTAssertEqual(PendingInstallResolver.resolve(p, serial: "S1", deviceVersion: p.toVersion, now: now), .updated(p.toVersion))
    }

    func testARolledBackMarkerNeverResolvesAsRestarting() {
        let m = OtaLifecycle.marker(after: .refused, partIndex: 0)
        let p = pending(m.phase, doneParts: m.doneParts)
        let old = FirmwareVersion(major: 99, minor: 29, patch: 40)
        XCTAssertEqual(PendingInstallResolver.resolve(p, serial: "S1", deviceVersion: old, now: Date(timeIntervalSinceReferenceDate: 1060)), .notFinished)
        XCTAssertFalse(FirmwareContinuation.isAwaitingPairing(pending: p, serial: "S1", now: Date(timeIntervalSinceReferenceDate: 1060)))
    }

    func testInstallerRollsTheMarkerBackBeforeDecidingOnARefusal() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let candidates = [here.appendingPathComponent("../../Sources/OpenCardMic"), here.appendingPathComponent("../../../app/Sources/OpenCardMic")]
        guard let dir = candidates.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("FirmwareInstaller.swift").path) }) else { throw XCTSkip("source not found") }
        let installer = try String(contentsOf: dir.appendingPathComponent("FirmwareInstaller.swift"), encoding: .utf8)
        let r = try XCTUnwrap(installer.range(of: "if outcome == .refused"))
        let tail = String(installer[r.lowerBound...].prefix(500))
        let rollback = try XCTUnwrap(tail.range(of: "hooks.persist(rolledBack.phase"))
        let decide = try XCTUnwrap(tail.range(of: "OtaRefusalPolicy.decide"))
        XCTAssertTrue(rollback.lowerBound < decide.lowerBound)
        XCTAssertTrue(installer.contains("await hooks.persist(.restarting, index + 1)"), "still saved before E6 for a real apply")
    }
}
