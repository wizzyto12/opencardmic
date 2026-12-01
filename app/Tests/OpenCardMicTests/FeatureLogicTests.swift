import XCTest
@testable import OpenCardMic

final class RecordProtocolTests: XCTestCase {
    private func ascii(_ s: String) -> [UInt8] { return Array(s.utf8) }

    func testRecordStateIdleAndRecording() {
        XCTAssertEqual(CardProtocol.parseRecordState([0x00]), RecordStateReport(state: .idle, durationS: nil, filename: nil))
        let r = CardProtocol.parseRecordState([0x01, 0x00, 0x2c] + ascii("20261201_140500.asr"))
        XCTAssertEqual(r?.state, .recording)
        XCTAssertEqual(r?.durationS, 44)
        XCTAssertEqual(r?.filename, "20261201_140500.asr")
        XCTAssertEqual(CardProtocol.parseRecordState([0x02, 0x01, 0x00])?.state, .paused)
        XCTAssertEqual(CardProtocol.parseRecordState([0x07])?.state, .unknown(7))
    }

    func testRecordStateMalformed() {
        XCTAssertNil(CardProtocol.parseRecordState([]))
        XCTAssertNil(CardProtocol.parseRecordState([0x01, 0x00, 0x2c] + [0x00, 0x01])?.filename)
        XCTAssertEqual(CardProtocol.parseRecordState([0x01, 0x00])?.durationS, nil)
    }

    func testStartAndStopReplies() {
        let s = CardProtocol.parseStartReply([0x01, 0x01] + ascii("20261201_140500.asr"))
        XCTAssertEqual(s, StartRecordReply(ok: true, state: .recording, filename: "20261201_140500.asr"))
        XCTAssertEqual(CardProtocol.parseStartReply([0x00])?.ok, false)
        XCTAssertNil(CardProtocol.parseStartReply([]))
        let stop = CardProtocol.parseStopReply([0x00, 0x01, 0x00, 0x2c] + ascii("20261201_140500.asr"))
        XCTAssertEqual(stop, StopRecordReply(ok: true, durationS: 44, filename: "20261201_140500.asr"))
        XCTAssertEqual(CardProtocol.parseStopReply([0x00, 0x01])?.ok, true)
        XCTAssertEqual(CardProtocol.parseStopReply([0x00, 0x00])?.ok, false)
        XCTAssertNil(CardProtocol.parseStopReply([0x00]))
    }

    func testDeleteReply() {
        XCTAssertTrue(CardProtocol.parseDeleteReply([0x01]))
        XCTAssertFalse(CardProtocol.parseDeleteReply([0x00]))
        XCTAssertFalse(CardProtocol.parseDeleteReply([]))
        XCTAssertFalse(CardProtocol.parseDeleteReply([0x02]))
    }

    func testSafetyLimitEncodingBounds() throws {
        XCTAssertEqual(try CardProtocol.encodeStartRecord(timeoutSec: 7200), [0x01, 0x1C, 0x20])
        XCTAssertEqual(try CardProtocol.encodeStartRecord(timeoutSec: 64_800), [0x01, 0xFD, 0x20])
        XCTAssertEqual(try CardProtocol.encodeStartRecord(timeoutSec: 10), [0x01, 0x00, 0x0A])
        XCTAssertThrowsError(try CardProtocol.encodeStartRecord(timeoutSec: 0))
        XCTAssertThrowsError(try CardProtocol.encodeStartRecord(timeoutSec: 64_801))
        XCTAssertEqual(RecordingLimit.seconds(hours: 2), 7200)
        XCTAssertEqual(RecordingLimit.seconds(hours: 0), 3600)
        XCTAssertEqual(RecordingLimit.seconds(hours: 99), 64_800)
        XCTAssertEqual(RecordingLimit.defaultHours, 2)
        XCTAssertEqual(CardProtocol.encodeStopRecord(), [0x02, 0x00])
    }

    func testRecordAndDeleteOpcodesAreGatedByScope() throws {
        let start = try CardProtocol.encodeStartRecord(timeoutSec: 600)
        XCTAssertThrowsError(try CardProtocol.validate(start))
        XCTAssertThrowsError(try CardProtocol.validate(start, scope: .cleanup))
        XCTAssertNoThrow(try CardProtocol.validate(start, scope: .recording))
        XCTAssertNoThrow(try CardProtocol.validate([0x02, 0x00], scope: .recording))
        for bad: [UInt8] in [[0x02], [0x02, 0x01], [0x02, 0x02], [0x01], [0x01, 0x00, 0x00], [0x01, 0x00]] {
            XCTAssertThrowsError(try CardProtocol.validate(bad, scope: .recording), CardProtocol.hex(bad))
        }
        XCTAssertThrowsError(try CardProtocol.validate([0x02, 0x00]))
        let del = try CardProtocol.encodeDelete(name: "20261201_140500.asr")
        XCTAssertEqual(del.first, 0x05)
        XCTAssertEqual(Int(del[1]), 19)
        XCTAssertThrowsError(try CardProtocol.validate(del))
        XCTAssertThrowsError(try CardProtocol.validate(del, scope: .recording))
        XCTAssertNoThrow(try CardProtocol.validate(del, scope: .cleanup))
        XCTAssertThrowsError(try CardProtocol.encodeDelete(name: "../x.asr"))
        XCTAssertThrowsError(try CardProtocol.validate([0x05, 0x03] + ascii("a.b"), scope: .cleanup))
        XCTAssertThrowsError(try CardProtocol.validate([0x05, 0x05] + ascii("20261201_140500.asr"), scope: .cleanup))
        XCTAssertThrowsError(try CardProtocol.validate([0x05], scope: .cleanup))
        for forbidden: [UInt8] in [[0x0B, 0x00], [0x09], [0xE9, 0xFF], [0x06, 0x01], [0xE6], [0xF6]] {
            for scope in [CommandScope.read, .recording, .cleanup] {
                XCTAssertThrowsError(try CardProtocol.validate(forbidden, scope: scope))
            }
        }
    }
}

final class CallStateMachineTests: XCTestCase {
    private func machine(_ app: AppRecording? = nil) -> CallRecordingMachine { return CallRecordingMachine(app: app) }

    func testConnectedCallOnIdleDeviceStartsOnce() {
        var m = machine()
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 1, device: .idle), .start)
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 1, device: .idle), .none)
        m.started(serial: "A", filename: "20261201_140500.asr", at: Date())
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 2, device: .recording), .none)
    }

    func testUserStartedRecordingIsNeverTouched() {
        var m = machine()
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 1, device: .recording), .none)
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 1, device: .paused), .none)
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 0, device: .recording), .none)
        XCTAssertNil(m.app)
    }

    func testEndOfCallStopsOnlyTheAppStartedRecording() {
        var m = machine(AppRecording(serial: "A", filename: nil, startedAt: Date()))
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 0, device: .recording), .stop)
        m.finished()
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 0, device: .recording), .none)
    }

    func testMissedEndStopsOnNextWakeAndForgetsWhenDeviceAlreadyStopped() {
        var m = machine(AppRecording(serial: "A", filename: "x", startedAt: Date()))
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 0, device: .recording), .stop)
        var n = machine(AppRecording(serial: "A", filename: "x", startedAt: Date()))
        XCTAssertEqual(n.decide(enabled: true, released: false, activeCalls: 0, device: .idle), .forget)
    }

    func testReleasedOrDisabledNeverStartsAndNeverReconnectsToStop() {
        var m = machine()
        XCTAssertEqual(m.decide(enabled: true, released: true, activeCalls: 1, device: .idle), .none)
        XCTAssertEqual(m.decide(enabled: false, released: false, activeCalls: 1, device: .idle), .none)
        var r = machine(AppRecording(serial: "A", filename: nil, startedAt: Date()))
        XCTAssertEqual(r.decide(enabled: true, released: true, activeCalls: 0, device: nil), .forget)
        XCTAssertFalse(r.needsDeviceState(enabled: true, released: true, activeCalls: 0))
    }

    func testUnknownDeviceStateDoesNothing() {
        var m = machine()
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 1, device: nil), .none)
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 1, device: .unknown(9)), .none)
        var s = machine(AppRecording(serial: "A", filename: nil, startedAt: Date()))
        XCTAssertEqual(s.decide(enabled: true, released: false, activeCalls: 0, device: nil), .none)
    }

    func testFailedStartAllowsRetryAndNeedsStateOnlyWhenRelevant() {
        var m = machine()
        XCTAssertTrue(m.needsDeviceState(enabled: true, released: false, activeCalls: 1))
        XCTAssertFalse(m.needsDeviceState(enabled: true, released: false, activeCalls: 0))
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 1, device: .idle), .start)
        XCTAssertFalse(m.needsDeviceState(enabled: true, released: false, activeCalls: 1))
        m.startFailed()
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 1, device: .idle), .start)
    }

    func testAppRecordingPersistsAsJSON() throws {
        let a = AppRecording(serial: "A", filename: "20261201_140500.asr", startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        let back = try JSONDecoder().decode(AppRecording.self, from: JSONEncoder().encode(a))
        XCTAssertEqual(back, a)
    }

    func testSettingsDefaultsAndNormalization() {
        var s = CallRecordingSettings()
        XCTAssertFalse(s.enabled)
        XCTAssertEqual(s.hours, 2)
        XCTAssertTrue(s.notify)
        XCTAssertFalse(s.keepAlive)
        s.hours = 40
        s.normalize()
        XCTAssertEqual(s.timeoutSec, 64_800)
    }
}

final class CleanupPolicyTests: XCTestCase {
    private let recName = "20261201_140500.asr"
    private let sha = String(repeating: "ab", count: 32)

    private func status(size: Int = 100, sha: String? = nil, ogg: Bool = true, dl: Int = 1, pr: Int = 0, name other: String? = nil) -> StatusResult {
        return .found(RecordingStatus(name: other ?? self.recName, asrSize: size, asrSHA256: sha ?? self.sha,
                                      oggReady: ogg, downloaded: dl, processed: pr))
    }

    private func good() -> CleanupInput {
        return CleanupInput(settings: CleanupSettings(enabled: true, requireConsumer: true),
                            released: false, stopping: false, connectedSerial: "A",
                            deviceState: .idle, recordingFilename: nil,
                            receipt: CleanupReceipt(serial: "A", name: recName, size: 100, sha256: sha),
                            listedSize: 100, listed: true, status: status())
    }

    private func eval(_ change: (inout CleanupInput) -> Void) -> CleanupDecision {
        var i = good()
        change(&i)
        return CleanupPolicy.evaluate(name: recName, i)
    }

    func testEligibleWhenEverythingHolds() {
        XCTAssertEqual(eval { _ in }, .eligible)
    }

    func testEachConditionFailing() {
        XCTAssertEqual(eval { $0.settings.enabled = false }, .blocked(.disabled))
        XCTAssertEqual(eval { $0.released = true }, .blocked(.released))
        XCTAssertEqual(eval { $0.stopping = true }, .blocked(.stopping))
        XCTAssertEqual(eval { $0.deviceState = .recording }, .blocked(.deviceNotIdle))
        XCTAssertEqual(eval { $0.deviceState = nil }, .blocked(.deviceNotIdle))
        XCTAssertEqual(eval { $0.deviceState = .paused }, .blocked(.deviceNotIdle))
        XCTAssertEqual(eval { $0.recordingFilename = self.recName }, .blocked(.currentlyRecording))
        XCTAssertEqual(eval { $0.receipt = nil }, .blocked(.noReceiptSha))
        XCTAssertEqual(eval { $0.receipt = CleanupReceipt(serial: "A", name: self.recName, size: 100, sha256: nil) }, .blocked(.noReceiptSha))
        XCTAssertEqual(eval { $0.receipt = CleanupReceipt(serial: "A", name: self.recName, size: 100, sha256: "short") }, .blocked(.noReceiptSha))
        XCTAssertEqual(eval { $0.receipt = CleanupReceipt(serial: "B", name: self.recName, size: 100, sha256: self.sha) }, .blocked(.serialMismatch))
        XCTAssertEqual(eval { $0.listed = false }, .blocked(.notListed))
        XCTAssertEqual(eval { $0.listedSize = 99 }, .blocked(.deviceSizeMismatch))
        XCTAssertEqual(eval { $0.listedSize = nil }, .blocked(.deviceSizeMismatch))
        XCTAssertEqual(eval { $0.status = .notFound }, .blocked(.serverNotFound))
        for s in [StatusResult.badRequest, .unauthorized, .forbidden, .serverError(503), .other(302), .malformed] {
            XCTAssertEqual(eval { $0.status = s }, .blocked(.statusUnavailable))
        }
        XCTAssertEqual(eval { $0.status = self.status(name: "20261201_140501.asr") }, .blocked(.statusMismatch))
        XCTAssertEqual(eval { $0.status = self.status(size: 101) }, .blocked(.serverSizeMismatch))
        XCTAssertEqual(eval { $0.status = self.status(sha: String(repeating: "cd", count: 32)) }, .blocked(.serverShaMismatch))
        XCTAssertEqual(eval { $0.status = self.status(ogg: false) }, .blocked(.oggNotReady))
        XCTAssertEqual(eval { $0.status = self.status(dl: 0, pr: 0) }, .blocked(.consumerMissing))
    }

    func testConsumerConditionFollowsTheSubToggle() {
        XCTAssertEqual(eval { $0.status = self.status(dl: 0, pr: 1) }, .eligible)
        XCTAssertEqual(eval { $0.status = self.status(dl: 0, pr: 0); $0.settings.requireConsumer = false }, .eligible)
    }

    func testOldRecordingsWithoutReceiptShaAreNeverEligible() {
        XCTAssertEqual(eval { $0.receipt = CleanupReceipt(serial: "A", name: self.recName, size: 100, sha256: nil) }, .blocked(.noReceiptSha))
    }

    func testBatchAbortClassification() {
        XCTAssertTrue(CleanupReason.serverShaMismatch.abortsBatch)
        XCTAssertTrue(CleanupReason.statusUnavailable.abortsBatch)
        XCTAssertTrue(CleanupReason.deviceNotIdle.abortsBatch)
        XCTAssertFalse(CleanupReason.consumerMissing.abortsBatch)
        XCTAssertFalse(CleanupReason.oggNotReady.abortsBatch)
        XCTAssertFalse(CleanupReason.noReceiptSha.abortsBatch)
    }

    func testStatusJSONParsing() {
        let ok = "{\"name\":\"\(recName)\",\"asr\":{\"size\":100,\"sha256\":\"\(sha)\"},\"ogg_ready\":true,\"consumers\":{\"downloaded\":1,\"processed\":0}}"
        XCTAssertEqual(StatusParser.parse(status: 200, body: Data(ok.utf8), name: recName), status())
        XCTAssertEqual(StatusParser.parse(status: 404, body: Data("{\"error\":\"not_found\"}".utf8), name: recName), .notFound)
        XCTAssertEqual(StatusParser.parse(status: 400, body: Data(), name: recName), .badRequest)
        XCTAssertEqual(StatusParser.parse(status: 403, body: Data(), name: recName), .forbidden)
        XCTAssertEqual(StatusParser.parse(status: 401, body: Data(), name: recName), .unauthorized)
        XCTAssertEqual(StatusParser.parse(status: 502, body: Data(), name: recName), .serverError(502))
        XCTAssertEqual(StatusParser.parse(status: 200, body: Data("<html/>".utf8), name: recName), .malformed)
        XCTAssertEqual(StatusParser.parse(status: 200, body: Data("{}".utf8), name: recName), .malformed)
        let badSha = ok.replacingOccurrences(of: sha, with: "zz")
        XCTAssertEqual(StatusParser.parse(status: 200, body: Data(badSha.utf8), name: recName), .malformed)
        let otherName = ok.replacingOccurrences(of: "\"name\":\"\(recName)\"", with: "\"name\":\"20261201_140501.asr\"")
        XCTAssertEqual(StatusParser.parse(status: 200, body: Data(otherName.utf8), name: recName), .malformed)
        let negative = ok.replacingOccurrences(of: "\"downloaded\":1", with: "\"downloaded\":-1")
        XCTAssertEqual(StatusParser.parse(status: 200, body: Data(negative.utf8), name: recName), .malformed)
    }

    func testDigestHeaderAndUploadMismatch() {
        XCTAssertEqual(DigestHeader.name, "X-Content-SHA256")
        XCTAssertEqual(DigestHeader.value(sha.uppercased()), sha)
        XCTAssertNil(DigestHeader.value("abc"))
        XCTAssertNil(DigestHeader.value(String(repeating: "g", count: 64)))
        XCTAssertEqual(ResponseValidator.upload(status: 400, body: Data("{\"error\":\"digest_mismatch\"}".utf8)), .digestMismatch)
        XCTAssertEqual(ResponseValidator.upload(status: 400, body: Data("{\"error\":\"bad recName\"}".utf8)), .failed(400))
    }

    func testReceiptsKeepTheDigestAndLegacyOnesHaveNone() {
        var r = ReceiptStore()
        r.migrateLegacy(names: [recName], server: "id:S", serial: "A")
        XCTAssertNil(r.sha256(servers: ["id:S"], serial: "A", name: recName, size: 100))
        r.add(server: "id:S", serial: "A", name: recName, size: 100, sha256: sha)
        XCTAssertEqual(r.sha256(servers: ["url:x", "id:S"], serial: "A", name: recName, size: 100), sha)
        XCTAssertNil(r.sha256(servers: ["id:S"], serial: "B", name: recName, size: 100))
        XCTAssertNil(r.sha256(servers: ["id:T"], serial: "A", name: recName, size: 100))
        XCTAssertNil(r.sha256(servers: ["id:S"], serial: "A", name: recName, size: 101))
        let again = ReceiptStore(entries: r.entries)
        XCTAssertEqual(again.sha256(servers: ["id:S"], serial: "A", name: recName, size: 100), sha)
        XCTAssertTrue(again.contains(servers: ["id:S"], serial: "A", name: recName, size: 100))
        var upgraded = ReceiptStore()
        upgraded.add(server: "s", serial: "A", name: recName, size: 5)
        XCTAssertNil(upgraded.sha256(servers: ["s"], serial: "A", name: recName, size: 5))
        upgraded.add(server: "s", serial: "A", name: recName, size: 5, sha256: sha)
        XCTAssertEqual(upgraded.sha256(servers: ["s"], serial: "A", name: recName, size: 5), sha)
        XCTAssertEqual(upgraded.entries.count, 1)
    }
}

final class HashAndAudioTests: XCTestCase {
    func testSHA256KnownVectors() {
        XCTAssertEqual(SHA256Hasher.hexDigest(of: Data()),
                       "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256Hasher.hexDigest(of: Data("abc".utf8)),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(SHA256Hasher.hexDigest(of: Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)),
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        XCTAssertEqual(SHA256Hasher.hexDigest(of: Data(repeating: 0x61, count: 1_000_000)),
                       "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    func testStreamingMatchesOneShotAndFileHashing() throws {
        var data = Data()
        for i in 0..<300_000 { data.append(UInt8(i & 0xFF)) }
        var s = SHA256Hasher()
        var offset = 0
        for step in [1, 63, 64, 65, 1000, 4096] where offset < data.count {
            s.update(data.subdata(in: offset..<min(data.count, offset + step)))
            offset += step
        }
        s.update(data.subdata(in: offset..<data.count))
        XCTAssertEqual(SHA256Hasher.hex(s.finalize()), SHA256Hasher.hexDigest(of: data))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sha-\(UUID().uuidString)")
        try data.write(to: url)
        XCTAssertEqual(SHA256Hasher.hexDigest(ofFile: url), SHA256Hasher.hexDigest(of: data))
        XCTAssertNil(SHA256Hasher.hexDigest(ofFile: url.appendingPathExtension("missing")))
    }

    func testSilentWAVIsAValidSilentPCM() {
        let d = SilentWAV.make(seconds: 1, sampleRate: 8000)
        XCTAssertEqual(d.count, 44 + 16000)
        XCTAssertEqual(String(decoding: d.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: d[8..<12], as: UTF8.self), "WAVE")
        XCTAssertEqual(String(decoding: d[36..<40], as: UTF8.self), "data")
        XCTAssertTrue(d[44...].allSatisfy { $0 == 0 })
        let riff = Int(d[4]) | (Int(d[5]) << 8) | (Int(d[6]) << 16) | (Int(d[7]) << 24)
        XCTAssertEqual(riff, d.count - 8)
    }

    func testDeletedHistoryPersistsInMeta() throws {
        var meta = CardMeta()
        meta.cleanupDeleted = 3
        let back = try JSONDecoder().decode(CardMeta.self, from: JSONEncoder().encode(meta))
        XCTAssertEqual(back.cleanupDeleted, 3)
    }
}

final class CallPreemptionTests: XCTestCase {
    func testCallStartDuringRunPreemptsAndStarts() {
        XCTAssertEqual(CallPreemptionPolicy.plan(enabled: true, released: false, activeCalls: 1, appRecording: false,
                                                 runActive: true, stopping: false), .stopRunThenStart)
    }

    func testNoPreemptionWhenNotNeeded() {
        let base = (true, false, 1, false, true, false)
        XCTAssertEqual(CallPreemptionPolicy.plan(enabled: false, released: base.1, activeCalls: base.2, appRecording: base.3, runActive: base.4, stopping: base.5), .none)
        XCTAssertEqual(CallPreemptionPolicy.plan(enabled: base.0, released: true, activeCalls: base.2, appRecording: base.3, runActive: base.4, stopping: base.5), .none)
        XCTAssertEqual(CallPreemptionPolicy.plan(enabled: base.0, released: base.1, activeCalls: 0, appRecording: base.3, runActive: base.4, stopping: base.5), .none)
        XCTAssertEqual(CallPreemptionPolicy.plan(enabled: base.0, released: base.1, activeCalls: base.2, appRecording: true, runActive: base.4, stopping: base.5), .none)
        XCTAssertEqual(CallPreemptionPolicy.plan(enabled: base.0, released: base.1, activeCalls: base.2, appRecording: base.3, runActive: false, stopping: base.5), .none)
        XCTAssertEqual(CallPreemptionPolicy.plan(enabled: base.0, released: base.1, activeCalls: base.2, appRecording: base.3, runActive: true, stopping: true), .none)
    }

    func testPreemptReasonIsNotAUserStopOrFailure() {
        XCTAssertFalse(CallPreemptionPolicy.pausesAutomatic(.preemptedByCall))
        XCTAssertFalse(CallPreemptionPolicy.showsStopped(.preemptedByCall))
        XCTAssertFalse(CallPreemptionPolicy.countsAsFailure(.preemptedByCall))
        XCTAssertTrue(CallPreemptionPolicy.pausesAutomatic(.user))
        XCTAssertTrue(CallPreemptionPolicy.showsStopped(.user))
        var c = RunControl()
        _ = c.begin()
        XCTAssertTrue(c.requestStop(.preemptedByCall))
        XCTAssertFalse(c.requestStop(.user))
        c.finish()
        XCTAssertEqual(c.stopState, .none)
        XCTAssertTrue(c.canStart)
    }

    func testStartFollowsOncePreemptedRunIsGone() {
        var m = CallRecordingMachine()
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 1, device: .idle), .start)
    }
}
