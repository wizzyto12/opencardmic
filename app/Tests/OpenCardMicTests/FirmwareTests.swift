import XCTest
@testable import OpenCardMic

final class FirmwareTests: XCTestCase {
    private func v(_ s: String) -> FirmwareVersion { return FirmwareVersion(s)! }

    private func part(_ target: OtaTarget = .main, size: Int = 3000) -> FirmwarePart {
        return FirmwarePart(target: target, size: size,
                            sha256: String(repeating: "ab", count: 32),
                            md5: "00112233445566778899aabbccddeeff")
    }

    private func release(version: String = "2.5.0", minSupported: String = "2.5.0", parts: [FirmwarePart]? = nil) -> FirmwareRelease {
        return FirmwareRelease(id: "rel-1", model: "TESTM", version: v(version), minSupported: v(minSupported),
                               parts: parts ?? [part()])
    }

    private func input(_ edit: (inout FirmwarePreflightInput) -> Void = { _ in }) -> FirmwarePreflightInput {
        var i = FirmwarePreflightInput(deviceBattery: 90, deviceRecording: false,
                                       deviceFreeKB: 100_000, phoneCallActive: false, phoneBattery: 80, phoneCharging: false)
        edit(&i)
        return i
    }

    func testVersionParsingAndOrdering() {
        XCTAssertEqual(FirmwareVersion("v19.29.26"), FirmwareVersion(major: 19, minor: 29, patch: 26))
        XCTAssertEqual(FirmwareVersion(" 14.29.26 ")?.description, "14.29.26")
        for bad in ["", "v", "1.2", "1.2.3.4", "a.b.c", "1..3", "1.2.-3", "1.2.3x", "1234.1.1", "v v1.2.3"] {
            XCTAssertNil(FirmwareVersion(bad), bad)
        }
        XCTAssertTrue(v("14.29.26") < v("19.29.26"))
        XCTAssertTrue(v("19.9.26") < v("19.29.26"))
        XCTAssertTrue(v("19.29.9") < v("19.29.26"))
        XCTAssertFalse(v("19.29.26") < v("19.29.26"))
    }

    func testVersionCodableIsAString() throws {
        let data = try JSONEncoder().encode([v("19.29.26")])
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "[\"19.29.26\"]")
        XCTAssertEqual(try JSONDecoder().decode([FirmwareVersion].self, from: data), [v("19.29.26")])
        XCTAssertThrowsError(try JSONDecoder().decode([FirmwareVersion].self, from: Data("[\"x\"]".utf8)))
    }

    func testSelectors() {
        XCTAssertEqual([OtaTarget.main, .mcu, .wifi].map { $0.prepareSelector }, [0x01, 0x00, 0x04])
        XCTAssertEqual([OtaTarget.main, .mcu, .wifi].map { $0.triggerSelector }, [0x02, 0x01, 0x03])
    }

    func testMD5Vectors() {
        XCTAssertEqual(MD5Hasher.hexDigest(of: Data()), "d41d8cd98f00b204e9800998ecf8427e")
        XCTAssertEqual(MD5Hasher.hexDigest(of: Data("abc".utf8)), "900150983cd24fb0d6963f7d28e17f72")
        XCTAssertEqual(MD5Hasher.hexDigest(of: Data("12345678901234567890123456789012345678901234567890123456789012345678901234567890".utf8)),
                       "57edf4a22be3c955ac49da2e2107b67a")
        var h = MD5Hasher()
        h.update(Data("1234567890123456789012345678901234567890".utf8))
        h.update(Data("1234567890123456789012345678901234567890".utf8))
        XCTAssertEqual(h.finalize().count, 16)
    }

    func testMd5BytesFromHex() {
        XCTAssertEqual(part().md5Bytes, [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff])
        XCTAssertNil(FirmwarePart(target: .main, size: 1, sha256: "", md5: "zz").md5Bytes)
        XCTAssertNil(FirmwarePart(target: .main, size: 1, sha256: "", md5: String(repeating: "g", count: 32)).md5Bytes)
    }

    func testStatus() {
        let r = release(version: "2.6.0", minSupported: "2.5.5")
        XCTAssertEqual(FirmwarePolicy.status(device: nil, release: r, releaseServer: "s", currentServer: "s", lastCheckOK: true), .unknown)
        XCTAssertEqual(FirmwarePolicy.status(device: v("1.0.0"), release: nil, releaseServer: "s", currentServer: "s", lastCheckOK: true), .upToDate)
        XCTAssertEqual(FirmwarePolicy.status(device: v("2.5.4"), release: r, releaseServer: "s", currentServer: "s", lastCheckOK: true), .required(r))
        XCTAssertEqual(FirmwarePolicy.status(device: v("2.5.5"), release: r, releaseServer: "s", currentServer: "s", lastCheckOK: true), .available(r))
        XCTAssertEqual(FirmwarePolicy.status(device: v("2.6.0"), release: r, releaseServer: "s", currentServer: "s", lastCheckOK: true), .upToDate)
        XCTAssertEqual(FirmwarePolicy.status(device: v("9.0.0"), release: r, releaseServer: "s", currentServer: "s", lastCheckOK: true), .upToDate)
    }

    func testNoticeAndSyncPause() {
        let r = release()
        XCTAssertEqual(FirmwarePolicy.notice(.required(r)), FirmwareNotice(text: "Update required", required: true))
        XCTAssertEqual(FirmwarePolicy.notice(.available(r)), FirmwareNotice(text: "Update available", required: false))
        XCTAssertNil(FirmwarePolicy.notice(.upToDate))
        XCTAssertNil(FirmwarePolicy.notice(.unknown))
        XCTAssertTrue(FirmwarePolicy.syncPaused(.required(r)))
        XCTAssertFalse(FirmwarePolicy.syncPaused(.available(r)))
        XCTAssertFalse(FirmwarePolicy.syncPaused(.unknown))
    }

    func testOnlySuccessfulCheckFromCurrentServerCanPauseSync() {
        let r = release()
        let server = "url:https://firmware.example.invalid"
        let otherServer = "url:https://previous.example.invalid"
        let cases: [(String, String?, String?, Bool, FirmwareStatus, Bool)] = [
            ("current server, successful check", server, server, true, .required(r), true),
            ("current server, failed check", server, server, false, .available(r), false),
            ("different server", otherServer, server, true, .upToDate, false),
            ("no configured server", server, nil, true, .upToDate, false),
            ("legacy release with no owner", nil, server, true, .available(r), false),
            ("no owner and no configured server", nil, nil, true, .upToDate, false)
        ]
        for (scenario, owner, current, checkOK, expectedStatus, paused) in cases {
            let status = FirmwarePolicy.status(device: v("2.4.0"), release: r, releaseServer: owner,
                                               currentServer: current, lastCheckOK: checkOK)
            XCTAssertEqual(status, expectedStatus, scenario)
            XCTAssertEqual(FirmwarePolicy.syncPaused(status), paused, scenario)
        }
    }

    func testPreflightAllClear() {
        XCTAssertEqual(FirmwarePolicy.preflight(input(), release: release()), [])
    }

    func testPreflightEachBlockerAlone() {
        let r = release(parts: [part(size: 2_048_000)])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.deviceBattery = 29 }, release: r), [.lowBattery])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.deviceBattery = 30 }, release: r), [])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.deviceRecording = true }, release: r), [.recording])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.phoneCallActive = true }, release: r), [.onCall])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.phoneBattery = 19 }, release: r), [.phoneBattery])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.phoneBattery = 20 }, release: r), [])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.deviceFreeKB = 1999 }, release: r), [.noSpace])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.deviceFreeKB = 2000 }, release: r), [])
    }

    func testChargingDoesNotExemptDeviceBatteryButExemptsPhone() {
        let r = release()
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.deviceBattery = 29 }, release: r), [.lowBattery])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.phoneBattery = 5; $0.phoneCharging = true }, release: r), [])
    }

    func testUnknownValuesNeverBlockAndOrderIsFixed() {
        let r = release()
        let unknown = input { $0.deviceBattery = nil; $0.deviceFreeKB = nil; $0.phoneBattery = nil }
        XCTAssertEqual(FirmwarePolicy.preflight(unknown, release: r), [])
        let all = input {
            $0.deviceBattery = 10; $0.deviceRecording = true
            $0.phoneCallActive = true; $0.phoneBattery = 5; $0.deviceFreeKB = 1
        }
        let blockers = FirmwarePolicy.preflight(all, release: r)
        XCTAssertEqual(blockers, [.lowBattery, .recording, .onCall, .phoneBattery, .noSpace])
        XCTAssertEqual(blockers.map(\.text),
                       ["Charge the device to 30%.", "Stop recording to install.", "Finish your call to install.",
                         "Plug in your iPhone to install.", "Free up space on the device."])
    }

    func testServerIsAskedEveryTimeExceptWithinTheDebounce() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func should(_ last: Date?, _ t: FirmwarePolicy.CheckTrigger) -> Bool {
            return FirmwarePolicy.shouldCheck(lastAttempt: last, now: now, trigger: t)
        }
        XCTAssertTrue(should(nil, .appeared))
        XCTAssertFalse(should(now.addingTimeInterval(-59), .appeared), "duplicate call within a minute")
        XCTAssertTrue(should(now.addingTimeInterval(-60), .appeared))
        XCTAssertTrue(should(now.addingTimeInterval(-3600), .appeared), "no hour-long cache")
        XCTAssertTrue(should(now.addingTimeInterval(-6 * 3600), .appeared))
        XCTAssertTrue(should(now.addingTimeInterval(30), .appeared), "clock moved back")
        for last in [nil, now, now.addingTimeInterval(-1)] as [Date?] {
            XCTAssertTrue(should(last, .explicit), "pull to refresh and the button always ask")
        }
        XCTAssertEqual(FirmwarePolicy.checkDebounce, 60)
    }

    func testPhaseLabelsAndProgress() {
        XCTAssertEqual([FirmwarePhase.downloading, .installing, .restarting].map { $0.label },
                       ["Downloading", "Installing", "Restarting"])
        XCTAssertEqual(FirmwareProgress(phase: .installing, fraction: 0.629, cancelable: true).percent, 62)
        XCTAssertEqual(FirmwareProgress(phase: .installing, fraction: 7, cancelable: true).percent, 100)
        XCTAssertEqual(FirmwareProgress(phase: .installing, fraction: .nan, cancelable: true).percent, 0)
        XCTAssertEqual(FirmwareProgressMath.overall(completedBytes: 100, currentBytes: 50, totalBytes: 300), 0.5)
        XCTAssertEqual(FirmwareProgressMath.overall(completedBytes: 0, currentBytes: 0, totalBytes: 0), 0)
    }

    func testPendingInstallResolution() {
        let now = Date(timeIntervalSince1970: 2_000_000)
        func pending(_ phase: FirmwarePhase, age: TimeInterval = 60) -> PendingInstall {
            return PendingInstall(releaseId: "rel-1", toVersion: v("2.5.0"), serial: "SN1", phase: phase,
                                  startedAt: now.addingTimeInterval(-age))
        }
        XCTAssertEqual(PendingInstallResolver.resolve(pending(.restarting), serial: "SN1", deviceVersion: v("2.5.0"), now: now),
                       .updated(v("2.5.0")))
        XCTAssertNil(PendingInstallResolver.resolve(pending(.restarting), serial: "SN1", deviceVersion: v("1.0.0"), now: now),
                     "Do not report an unfinished restart while the ten-minute grace period is active")
        XCTAssertEqual(PendingInstallResolver.resolve(pending(.installing), serial: "SN1", deviceVersion: v("1.0.0"), now: now),
                       .notFinished)
        XCTAssertEqual(PendingInstallResolver.resolve(pending(.downloading), serial: "SN1", deviceVersion: v("1.0.0"), now: now),
                       .discard)
        XCTAssertEqual(PendingInstallResolver.resolve(pending(.restarting, age: 90_000), serial: "SN1", deviceVersion: v("1.0.0"), now: now),
                       .discard)
        XCTAssertNil(PendingInstallResolver.resolve(pending(.restarting), serial: "OTHER", deviceVersion: v("2.5.0"), now: now))
        XCTAssertNil(PendingInstallResolver.resolve(pending(.restarting), serial: "SN1", deviceVersion: nil, now: now))
    }

    func testPendingInstallRoundTrips() throws {
        let p = PendingInstall(releaseId: "rel-1", toVersion: v("2.5.0"), serial: "SN1", phase: .restarting,
                               startedAt: Date(timeIntervalSince1970: 5))
        let back = try JSONDecoder().decode(PendingInstall.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back, p)
    }

    func testRestartGraceStartsAtTriggerAndReportsUnfinishedOnlyOnceAcrossRelaunch() throws {
        let restartedAt = Date(timeIntervalSince1970: 2_000_000)
        let target = v("2.5.0")
        let oldVersion = v("2.4.0")
        let pending = PendingInstall(releaseId: "rel-1", toVersion: target, serial: "SN1", phase: .restarting,
                                     startedAt: restartedAt.addingTimeInterval(-3600), restartedAt: restartedAt)
        let graceEnd = restartedAt.addingTimeInterval(10 * 60)
        let beforeGraceEnd = graceEnd.addingTimeInterval(-1)

        XCTAssertEqual(PendingInstallResolver.resolve(pending, serial: "SN1", deviceVersion: target, now: restartedAt),
                       .updated(target), "The target version confirms success even within the grace period")
        XCTAssertNil(PendingInstallResolver.resolve(pending, serial: "SN1", deviceVersion: oldVersion, now: beforeGraceEnd),
                     "Use restartedAt, not the age of the download or install")
        let outcome = try XCTUnwrap(PendingInstallResolver.resolve(pending, serial: "SN1", deviceVersion: oldVersion,
                                                                  now: graceEnd))
        XCTAssertEqual(outcome, .notFinished)

        let retained = try XCTUnwrap(PendingInstallResolver.afterOutcome(pending, outcome))
        var expected = pending
        expected.reported = true
        XCTAssertEqual(retained, expected)
        let saved = try JSONEncoder().encode(retained)
        let reopened = try JSONDecoder().decode(PendingInstall.self, from: saved)
        XCTAssertEqual(reopened, expected)
        let later = graceEnd.addingTimeInterval(60)
        XCTAssertNil(PendingInstallResolver.resolve(reopened, serial: "SN1", deviceVersion: oldVersion, now: later),
                     "Do not repeat the message after reopening the app")
        let updated = try XCTUnwrap(PendingInstallResolver.resolve(reopened, serial: "SN1", deviceVersion: target,
                                                                  now: later))
        XCTAssertEqual(updated, .updated(target))
        XCTAssertNil(PendingInstallResolver.afterOutcome(reopened, updated), "Clear the record after success")
    }

    func testReportedPendingInstallIsDiscardedAfterTwentyFourHours() {
        let startedAt = Date(timeIntervalSince1970: 2_000_000)
        let pending = PendingInstall(releaseId: "rel-1", toVersion: v("2.5.0"), serial: "SN1", phase: .restarting,
                                     startedAt: startedAt, restartedAt: startedAt.addingTimeInterval(60), reported: true)
        let oldVersion = v("2.4.0")
        let twentyFourHours = startedAt.addingTimeInterval(24 * 3600)

        XCTAssertNil(PendingInstallResolver.resolve(pending, serial: "SN1", deviceVersion: oldVersion,
                                                   now: twentyFourHours), "Exactly 24 hours is not stale yet")
        XCTAssertEqual(PendingInstallResolver.resolve(pending, serial: "SN1", deviceVersion: oldVersion,
                                                      now: twentyFourHours.addingTimeInterval(1)),
                       .discard, "Discard a stale install even if the unfinished verdict was already reported")
        XCTAssertNil(PendingInstallResolver.afterOutcome(pending, .discard))
    }

    func testLegacyPendingInstallJSONStillDecodesAndUsesStartedAtForGrace() throws {
        let json = #"{"releaseId":"rel-1","toVersion":"2.5.0","serial":"SN1","phase":"restarting","startedAt":42}"#
        let pending = try JSONDecoder().decode(PendingInstall.self, from: Data(json.utf8))
        let startedAt = Date(timeIntervalSinceReferenceDate: 42)
        XCTAssertEqual(pending, PendingInstall(releaseId: "rel-1", toVersion: v("2.5.0"), serial: "SN1",
                                               phase: .restarting, startedAt: startedAt, restartedAt: nil, reported: false))
        XCTAssertEqual(PendingInstallResolver.resolve(pending, serial: "SN1", deviceVersion: v("2.4.0"),
                                                      now: startedAt.addingTimeInterval(600)), .notFinished)
    }

    func testOnlyPostTriggerFailureKeepsPendingRecordAfterRun() {
        XCTAssertTrue(PendingInstallResolver.keepsRecordAfterRun(succeeded: false, phase: .restarting))
        XCTAssertFalse(PendingInstallResolver.keepsRecordAfterRun(succeeded: true, phase: .restarting))
        for phase: FirmwarePhase? in [nil, .downloading, .installing] {
            XCTAssertFalse(PendingInstallResolver.keepsRecordAfterRun(succeeded: false, phase: phase))
        }
    }

    func testFirmwareApplyWaitsForTargetUntilNinetySecondDeadline() {
        let target = v("2.5.0")
        let oldVersion = v("2.4.0")

        XCTAssertEqual(FirmwareApplyPolicy.decide(reported: target, target: target, elapsed: 0), .done)
        XCTAssertEqual(FirmwareApplyPolicy.decide(reported: target, target: target, elapsed: 91), .done)
        for reported: FirmwareVersion? in [oldVersion, nil] {
            XCTAssertEqual(FirmwareApplyPolicy.decide(reported: reported, target: target, elapsed: 89.999), .wait)
            XCTAssertEqual(FirmwareApplyPolicy.decide(reported: reported, target: target, elapsed: 90), .fail)
            XCTAssertEqual(FirmwareApplyPolicy.decide(reported: reported, target: target, elapsed: 91), .fail)
        }
    }

    func testOTAChunkerKeepsWritesAndBytesIntactAcrossFileReadBoundaries() throws {
        let bytes = Data((0..<518_656).map { offset in
            UInt8(truncatingIfNeeded: offset ^ (offset >> 8) ^ (offset >> 16))
        })
        let fixedReads: () -> Int = { 65_536 }
        var seed: UInt64 = 42
        let unevenReads: () -> Int = {
            seed = 2_862_933_555_777_941_757 &* seed &+ 3_037_000_493
            return 1 + Int((seed >> 32) % 70_000)
        }

        for (scenario, readSize) in [("64 KiB reads", fixedReads), ("seeded uneven reads", unevenReads)] {
            var chunker = OTAChunker(chunkSize: 500)
            var chunks: [Data] = []
            var offset = 0
            while offset < bytes.count {
                let end = min(offset + readSize(), bytes.count)
                chunks.append(contentsOf: chunker.push(bytes.subdata(in: offset..<end)))
                offset = end
            }

            XCTAssertEqual(chunks.count, 1_037, scenario)
            XCTAssertNil(chunks.firstIndex { $0.count != 500 }, "Every write before the tail must be 500 B: \(scenario)")
            let tail = try XCTUnwrap(chunker.finish(), scenario)
            XCTAssertEqual(tail.count, 156, scenario)
            XCTAssertNil(chunker.finish(), "Return the remainder only once: \(scenario)")
            chunks.append(tail)
            XCTAssertEqual(Data(chunks.joined()), bytes, "No missing, reordered or duplicated bytes: \(scenario)")
        }
    }

    func testOTAChunkerEmitsNoEmptyWritesForEmptyInputOrExactMultiple() {
        let first = Data(repeating: 0x37, count: 500)
        let second = Data(repeating: 0x92, count: 500)
        var chunker = OTAChunker(chunkSize: 500)

        XCTAssertEqual(chunker.push(Data()), [])
        XCTAssertEqual(chunker.push(first + second.prefix(1)), [first])
        XCTAssertEqual(chunker.push(Data()), [], "An empty push cannot flush the one buffered byte")
        XCTAssertEqual(chunker.push(Data(second.dropFirst())), [second])
        XCTAssertNil(chunker.finish(), "An exact multiple of 500 B has no trailing write")
    }

    func testRepliesParse() {
        XCTAssertEqual(FirmwareReply.parse([0x01]), .ready)
        XCTAssertEqual(FirmwareReply.parse([0x00]), .notReady(0))
        XCTAssertEqual(FirmwareReply.parse([0x04]), .notReady(4))
        XCTAssertEqual(FirmwareReply.parse([0x02]), .verified)
        XCTAssertEqual(FirmwareReply.parse([0x03]), .mismatch)
        XCTAssertEqual(FirmwareReply.parse([0x09]), .unknown(9))
        XCTAssertEqual(FirmwareReply.parse([]), .unknown(0xFF))
    }

    func testEncodersMatchTheLiveProtocol() throws {
        let md5 = [UInt8](0..<16)
        XCTAssertEqual(try CardProtocol.encodeOtaPrepare(target: .main, md5: md5), [0xF6, 0x01] + md5)
        XCTAssertEqual(try CardProtocol.encodeOtaPrepare(target: .mcu, md5: md5), [0xF6, 0x00] + md5)
        XCTAssertEqual(try CardProtocol.encodeOtaPrepare(target: .wifi, md5: md5), [0xF6, 0x04] + md5)
        XCTAssertThrowsError(try CardProtocol.encodeOtaPrepare(target: .main, md5: [1, 2, 3]))
        XCTAssertEqual(CardProtocol.encodeOtaFinalize(), [0xF6, 0x02])
        XCTAssertEqual(CardProtocol.encodeOtaTrigger(target: .main), [0xE6, 0x02])
        XCTAssertEqual(CardProtocol.encodeOtaTrigger(target: .mcu), [0xE6, 0x01])
        XCTAssertEqual(CardProtocol.encodeOtaTrigger(target: .wifi), [0xE6, 0x03])
        XCTAssertEqual(CardProtocol.otaDataCharacteristic, "6E400005-B5A3-F393-E0A9-E50E24DCCA9E")
        XCTAssertEqual(CardProtocol.otaChunkSize(maxWriteWithResponse: 512), 500)
        XCTAssertEqual(CardProtocol.otaChunkSize(maxWriteWithResponse: 244), 244)
        XCTAssertEqual(CardProtocol.otaChunkSize(maxWriteWithResponse: 0), 1)
    }

    func testAllowlistFirmwareCommandsOnlyWithFirmwareScope() throws {
        let md5 = [UInt8](repeating: 0xAB, count: 16)
        for sel: UInt8 in [0x00, 0x01, 0x04] {
            XCTAssertNoThrow(try CardProtocol.validate([0xF6, sel] + md5, scope: .firmware))
            XCTAssertThrowsError(try CardProtocol.validate([0xF6, sel] + md5))
            XCTAssertThrowsError(try CardProtocol.validate([0xF6, sel] + md5, scope: .recording))
            XCTAssertThrowsError(try CardProtocol.validate([0xF6, sel] + md5, scope: .cleanup))
        }
        XCTAssertNoThrow(try CardProtocol.validate([0xF6, 0x02], scope: .firmware))
        XCTAssertThrowsError(try CardProtocol.validate([0xF6, 0x02]))
        for sel: UInt8 in [0x01, 0x02, 0x03] {
            XCTAssertNoThrow(try CardProtocol.validate([0xE6, sel], scope: .firmware))
            XCTAssertThrowsError(try CardProtocol.validate([0xE6, sel]))
            XCTAssertThrowsError(try CardProtocol.validate([0xE6, sel], scope: .cleanup))
        }
    }

    func testAllowlistRejectsMalformedFirmwareCommands() {
        let md5 = [UInt8](repeating: 0xAB, count: 16)
        let bad: [[UInt8]] = [
            [0xF6], [0xF6, 0x03], [0xF6, 0x05] + md5, [0xF6, 0x02] + md5, [0xF6, 0x01] + [UInt8](md5.dropLast()),
            [0xF6, 0x01] + md5 + [0x00], [0xF6, 0x02, 0x00], [0xF6, 0x00],
            [0xE6], [0xE6, 0x00], [0xE6, 0x04], [0xE6, 0xFF], [0xE6, 0x02, 0x00], [0xE6, 0x01, 0x02]
        ]
        for frame in bad {
            XCTAssertThrowsError(try CardProtocol.validate(frame, scope: .firmware), CardProtocol.hex(frame))
        }
    }

    func testFileCheckAcceptsOnlyAnExactMatch() throws {
        let data = Data((0..<3000).map { UInt8(($0 * 7 + 3) % 256) })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fw-check-\(UUID().uuidString).bin")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let good = FirmwarePart(target: .main, size: data.count, sha256: SHA256Hasher.hexDigest(of: data), md5: MD5Hasher.hexDigest(of: data))
        XCTAssertTrue(FirmwareFileCheck.verify(url, part: good))
        XCTAssertFalse(FirmwareFileCheck.verify(url, part: FirmwarePart(target: .main, size: data.count - 1, sha256: good.sha256, md5: good.md5)))
        XCTAssertFalse(FirmwareFileCheck.verify(url, part: FirmwarePart(target: .main, size: data.count + 1, sha256: good.sha256, md5: good.md5)))
        XCTAssertFalse(FirmwareFileCheck.verify(url, part: FirmwarePart(target: .main, size: data.count, sha256: String(repeating: "0", count: 64), md5: good.md5)))
        XCTAssertFalse(FirmwareFileCheck.verify(url, part: FirmwarePart(target: .main, size: data.count, sha256: good.sha256, md5: String(repeating: "0", count: 32))))
        XCTAssertFalse(FirmwareFileCheck.verify(url.appendingPathExtension("missing"), part: good))
    }

    func testServerJSONDecodes() throws {
        let json = """
        {"release": {"id": "rel-1", "model": "TESTM", "serialPrefixes": ["TST1"], "version": "2.5.0",
         "minSupported": "2.0.0", "createdAt": "2026-12-02T10:00:00Z",
         "parts": [{"target": "main", "file": "main.bin", "size": 3000, "sha256": "\(String(repeating: "a", count: 64))",
                    "md5": "\(String(repeating: "b", count: 32))"}]}, "status": "available"}
        """
        let r = try JSONDecoder().decode(FirmwareLatestResponse.self, from: Data(json.utf8))
        XCTAssertEqual(r.release?.version, v("2.5.0"))
        XCTAssertEqual(r.release?.parts.first?.target, .main)
        XCTAssertEqual(r.release?.totalBytes, 3000)
        let none = try JSONDecoder().decode(FirmwareLatestResponse.self, from: Data("{\"release\": null, \"status\": \"upToDate\"}".utf8))
        XCTAssertNil(none.release)
    }

    func testFailureTextIsOneLine() {
        XCTAssertEqual(FirmwareFailureText.make("The device disconnected"), "Connection to device lost")
        XCTAssertEqual(FirmwareFailureText.make("Connection lost after 5 bytes"), "Connection to device lost")
        XCTAssertEqual(FirmwareFailureText.make("Device not ready"), "Device not ready")
        XCTAssertEqual(FirmwareFailureText.make("  "), "Update failed")
    }

    func testIdleHeadlineWhenSyncIsPaused() {
        XCTAssertEqual(HomeLogic.idleHeadline(states: [], pending: 0, lastSyncOK: true, serverOK: true,
                                              hasLastSync: true, syncPaused: true), .syncPaused)
        XCTAssertEqual(IdleHeadline.syncPaused.text, "Sync paused")
        XCTAssertEqual(HomeLogic.idleHeadline(states: [], pending: 0, lastSyncOK: true, serverOK: true,
                                              hasLastSync: true, stopped: true, syncPaused: true), .stopped)
        XCTAssertEqual(HomeLogic.idleHeadline(states: [], pending: 0, lastSyncOK: false, serverOK: true,
                                              hasLastSync: false), .ready)
    }

    // MARK: automatic preparation (USB disk mode, Wi-Fi)

    private final class FakeDevice {
        var usbOn: Bool
        var wifiOn: Bool
        var usbIgnoresOff = false
        var sent: [[UInt8]] = []
        init(usbOn: Bool = false, wifiOn: Bool = false) { self.usbOn = usbOn; self.wifiOn = wifiOn }

        func handle(_ frame: [UInt8], _ reply: UInt8) -> [UInt8]? {
            sent.append(frame)
            switch frame {
            case [0xE4, 0x00]: if !usbIgnoresOff { usbOn = false }; return [0x00]
            case [0xF3, 0x00]: wifiOn = false; return [0x00]
            case [0xE4]: return [usbOn ? 0x01 : 0x00]
            case [0xF3]: return [wifiOn ? 0x01 : 0x00]
            default: return nil
            }
        }
    }

    func testUsbOnIsSwitchedOffAndInstallProceeds() async throws {
        let device = FakeDevice(usbOn: true, wifiOn: true)
        let prepare = FirmwarePrepare(send: { frame, reply in device.handle(frame, reply) })
        // Neither USB nor Wi-Fi is a blocker, so the preflight passes and the preparation runs.
        XCTAssertEqual(FirmwarePolicy.preflight(input(), release: release()), [])
        try await prepare.run(usbOn: device.usbOn, wifiOn: device.wifiOn)
        XCTAssertFalse(device.usbOn)
        XCTAssertFalse(device.wifiOn)
        XCTAssertEqual(device.sent, [[0xE4, 0x00], [0xE4], [0xF3, 0x00], [0xF3]])
        for frame in device.sent { XCTAssertNoThrow(try CardProtocol.validate(frame, scope: .firmware)) }
    }

    func testNothingIsSentWhenUsbAndWifiAreAlreadyOff() async throws {
        let device = FakeDevice()
        try await FirmwarePrepare(send: { frame, reply in device.handle(frame, reply) }).run(usbOn: false, wifiOn: false)
        XCTAssertTrue(device.sent.isEmpty)
    }

    func testRecordingAndCallStillBlock() {
        let r = release()
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.deviceRecording = true }, release: r), [.recording])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.phoneCallActive = true }, release: r), [.onCall])
    }

    func testUnconfirmedUsbOffFailsWithAShortMessage() async {
        let device = FakeDevice(usbOn: true)
        device.usbIgnoresOff = true
        let prepare = FirmwarePrepare(send: { frame, reply in device.handle(frame, reply) })
        do {
            try await prepare.run(usbOn: true, wifiOn: true)
            XCTFail("expected a failure")
        } catch let e as FirmwarePrepareFailure {
            XCTAssertEqual(e, .usb)
            XCTAssertEqual(e.errorDescription, "Couldn't turn off USB disk mode.")
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertFalse(device.sent.contains([0xF3, 0x00]), "Wi-Fi is not touched after USB failed")
    }

    func testNoReplyToTheRequeryIsNotConfirmation() async {
        let prepare = FirmwarePrepare(send: { _, _ in nil })
        do {
            try await prepare.run(usbOn: false, wifiOn: true)
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual(error as? FirmwarePrepareFailure, .wifi)
        }
    }

    // MARK: checks

    // MARK: sheet logic

    func testSlotShowsOnlyTheFirstUnmetConditionInOrder() {
        XCTAssertEqual(FirmwareSlot.resolve(hasSnapshot: false, readFailed: false, blockers: []), .checking)
        XCTAssertEqual(FirmwareSlot.checking.text, "Checking device…")
        XCTAssertFalse(FirmwareSlot.checking.installEnabled)
        XCTAssertEqual(FirmwareSlot.resolve(hasSnapshot: true, readFailed: true, blockers: []), .readFailed)
        XCTAssertEqual(FirmwareSlot.readFailed.text, "Keep the device nearby.")
        let slot = FirmwareSlot.resolve(hasSnapshot: true, readFailed: false, blockers: [.lowBattery, .recording])
        XCTAssertEqual(slot, .blocker(.lowBattery))
        XCTAssertEqual(slot.text, "Charge the device to 30%.")
        XCTAssertFalse(slot.installEnabled)
        let clear = FirmwareSlot.resolve(hasSnapshot: true, readFailed: false, blockers: [])
        XCTAssertNil(clear.text)
        XCTAssertTrue(clear.installEnabled)
    }

    func testContinuationAndFailureSafety() {
        let now = Date(timeIntervalSince1970: 4_000_000)
        func pending(_ phase: FirmwarePhase, restarted: TimeInterval? = nil, serial: String = "S1") -> PendingInstall {
            return PendingInstall(releaseId: "r", toVersion: v("2.5.0"), serial: serial, phase: phase,
                                  startedAt: now.addingTimeInterval(-3000),
                                  restartedAt: restarted.map { now.addingTimeInterval(-$0) })
        }
        XCTAssertTrue(FirmwareContinuation.isAwaitingPairing(pending: pending(.restarting, restarted: 30), serial: "S1", now: now))
        XCTAssertFalse(FirmwareContinuation.isAwaitingPairing(pending: pending(.restarting, restarted: 30), serial: "S2", now: now))
        XCTAssertFalse(FirmwareContinuation.isAwaitingPairing(pending: pending(.installing), serial: "S1", now: now),
                       "a lock before the apply trigger is ordinary pairing")
        XCTAssertFalse(FirmwareContinuation.isAwaitingPairing(pending: pending(.restarting, restarted: 3600), serial: "S1", now: now))
        XCTAssertFalse(FirmwareContinuation.isAwaitingPairing(pending: nil, serial: "S1", now: now))
        XCTAssertTrue(FirmwareContinuation.failureIsSafe(pendingPhase: nil))
        XCTAssertTrue(FirmwareContinuation.failureIsSafe(pendingPhase: .installing))
        XCTAssertFalse(FirmwareContinuation.failureIsSafe(pendingPhase: .restarting))
    }

    func testVersionIsUnknownWhileLockedOrUnresolved() {
        let cached = v("19.29.26")
        func pending(_ phase: FirmwarePhase, reported: Bool = false) -> PendingInstall {
            return PendingInstall(releaseId: "r", toVersion: v("99.29.13"), serial: "S1", phase: phase,
                                  startedAt: Date(), restartedAt: Date(), reported: reported)
        }
        func trusted(_ lock: CardLockStatus, _ p: PendingInstall?, serial: String = "S1") -> FirmwareVersion? {
            return FirmwareVersionTrust.trusted(cached: cached, lock: lock, pending: p, serial: serial)
        }
        XCTAssertEqual(trusted(.unlocked, nil), cached)
        for lock in [CardLockStatus.needsPairing, .pairRejected, .pairTimedOut] {
            XCTAssertNil(trusted(lock, nil), "a locked device's cached version is stale")
        }
        XCTAssertNil(trusted(.unlocked, pending(.restarting)), "applied but not yet read back")
        XCTAssertEqual(trusted(.unlocked, pending(.restarting, reported: true)), cached, "a fresh read already confirmed it")
        XCTAssertEqual(trusted(.unlocked, pending(.installing)), cached)
        XCTAssertEqual(trusted(.unlocked, pending(.restarting), serial: "S2"), cached)
    }

    func testMultiPartInstallIsNotDeclaredFailedBetweenParts() {
        let now = Date(timeIntervalSince1970: 5_000_000)
        let first = PendingInstall(releaseId: "r", toVersion: v("2.5.0"), serial: "S", phase: .restarting,
                                   startedAt: now.addingTimeInterval(-3000), restartedAt: now.addingTimeInterval(-2000),
                                   doneParts: 1, totalParts: 2)
        XCTAssertTrue(first.hasPartsLeft)
        XCTAssertNil(PendingInstallResolver.resolve(first, serial: "S", deviceVersion: v("2.4.9"), now: now),
                     "an intermediate version after the first part is not 'didn't finish'")
        XCTAssertEqual(PendingInstallResolver.resolve(first, serial: "S", deviceVersion: v("2.5.0"), now: now), .updated(v("2.5.0")))
        var last = first
        last.doneParts = 2
        XCTAssertFalse(last.hasPartsLeft)
        XCTAssertEqual(PendingInstallResolver.resolve(last, serial: "S", deviceVersion: v("2.4.9"), now: now), .notFinished)
    }

    func testOldPendingRecordsDecodeAsSinglePart() throws {
        let json = """
        {"releaseId":"r","toVersion":"2.5.0","serial":"S","phase":"restarting","startedAt":700000000}
        """
        let p = try JSONDecoder().decode(PendingInstall.self, from: Data(json.utf8))
        XCTAssertEqual(p.totalParts, 1)
        XCTAssertEqual(p.doneParts, 1)
        XCTAssertFalse(p.hasPartsLeft)
        let again = try JSONDecoder().decode(PendingInstall.self, from: try JSONEncoder().encode(
            PendingInstall(releaseId: "r", toVersion: v("2.5.0"), serial: "S", phase: .restarting, startedAt: Date(), doneParts: 1, totalParts: 3)))
        XCTAssertEqual(again.doneParts, 1)
        XCTAssertEqual(again.totalParts, 3)
    }
}
