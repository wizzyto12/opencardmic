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
        var i = FirmwarePreflightInput(deviceBattery: 90, deviceRecording: false, deviceWifiOn: false,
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
        XCTAssertEqual(FirmwarePolicy.status(device: nil, release: r), .unknown)
        XCTAssertEqual(FirmwarePolicy.status(device: v("1.0.0"), release: nil), .upToDate)
        XCTAssertEqual(FirmwarePolicy.status(device: v("2.5.4"), release: r), .required(r))
        XCTAssertEqual(FirmwarePolicy.status(device: v("2.5.5"), release: r), .available(r))
        XCTAssertEqual(FirmwarePolicy.status(device: v("2.6.0"), release: r), .upToDate)
        XCTAssertEqual(FirmwarePolicy.status(device: v("9.0.0"), release: r), .upToDate)
    }

    func testNoticeAndSyncPause() {
        let r = release()
        XCTAssertEqual(FirmwarePolicy.notice(.required(r)), FirmwareNotice(text: "Update required to sync", required: true))
        XCTAssertEqual(FirmwarePolicy.notice(.available(r)), FirmwareNotice(text: "Update available", required: false))
        XCTAssertNil(FirmwarePolicy.notice(.upToDate))
        XCTAssertNil(FirmwarePolicy.notice(.unknown))
        XCTAssertTrue(FirmwarePolicy.syncPaused(.required(r)))
        XCTAssertFalse(FirmwarePolicy.syncPaused(.available(r)))
        XCTAssertFalse(FirmwarePolicy.syncPaused(.unknown))
    }

    func testPreflightAllClear() {
        XCTAssertEqual(FirmwarePolicy.preflight(input(), release: release()), [])
    }

    func testPreflightEachBlockerAlone() {
        let r = release(parts: [part(size: 2_048_000)])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.deviceBattery = 69 }, release: r), [.lowBattery])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.deviceBattery = 70 }, release: r), [])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.deviceRecording = true }, release: r), [.recording])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.deviceWifiOn = true }, release: r), [.wifiOn])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.phoneCallActive = true }, release: r), [.onCall])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.phoneBattery = 19 }, release: r), [.phoneBattery])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.phoneBattery = 20 }, release: r), [])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.deviceFreeKB = 1999 }, release: r), [.noSpace])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.deviceFreeKB = 2000 }, release: r), [])
    }

    func testChargingDoesNotExemptDeviceBatteryButExemptsPhone() {
        let r = release()
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.deviceBattery = 30 }, release: r), [.lowBattery])
        XCTAssertEqual(FirmwarePolicy.preflight(input { $0.phoneBattery = 5; $0.phoneCharging = true }, release: r), [])
    }

    func testUnknownValuesNeverBlockAndOrderIsFixed() {
        let r = release()
        let unknown = input { $0.deviceBattery = nil; $0.deviceFreeKB = nil; $0.phoneBattery = nil }
        XCTAssertEqual(FirmwarePolicy.preflight(unknown, release: r), [])
        let all = input {
            $0.deviceBattery = 10; $0.deviceRecording = true; $0.deviceWifiOn = true
            $0.phoneCallActive = true; $0.phoneBattery = 5; $0.deviceFreeKB = 1
        }
        XCTAssertEqual(FirmwarePolicy.preflight(all, release: r),
                       [.lowBattery, .recording, .wifiOn, .onCall, .phoneBattery, .noSpace])
        XCTAssertEqual([FirmwareBlocker.lowBattery, .recording, .wifiOn, .onCall, .phoneBattery, .noSpace].map { $0.text },
                       ["Charge the device to 70%", "Stop recording first", "Turn off the device's Wi-Fi",
                        "Finish the call first", "Charge your phone", "Free up space on the device"])
    }

    func testCheckInterval() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(FirmwarePolicy.shouldCheck(lastChecked: nil, now: now, force: false))
        XCTAssertFalse(FirmwarePolicy.shouldCheck(lastChecked: now.addingTimeInterval(-3600), now: now, force: false))
        XCTAssertTrue(FirmwarePolicy.shouldCheck(lastChecked: now.addingTimeInterval(-6 * 3600), now: now, force: false))
        XCTAssertTrue(FirmwarePolicy.shouldCheck(lastChecked: now.addingTimeInterval(-60), now: now, force: true))
        XCTAssertTrue(FirmwarePolicy.shouldCheck(lastChecked: now.addingTimeInterval(60), now: now, force: false))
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
        XCTAssertEqual(PendingInstallResolver.resolve(pending(.restarting), serial: "SN1", deviceVersion: v("1.0.0"), now: now),
                       .notFinished)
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
}
