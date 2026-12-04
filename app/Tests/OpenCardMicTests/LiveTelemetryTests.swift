import XCTest
@testable import OpenCardMic

final class LiveTelemetryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testBatteryFrameCarriesPercentAndCharging() {
        XCTAssertEqual(LiveTelemetry.parse(op: 0xE1, payload: [64, 1]), .battery(percent: 64, charging: true))
        XCTAssertEqual(LiveTelemetry.parse(op: 0xE1, payload: [64, 0]), .battery(percent: 64, charging: false))
        XCTAssertEqual(LiveTelemetry.parse(op: 0xE1, payload: [64, 2]), .battery(percent: 64, charging: false), "24 reports 2 and 0 as off the charger")
        XCTAssertEqual(LiveTelemetry.parse(op: 0xE1, payload: [64]), .battery(percent: 64, charging: nil))
        XCTAssertNil(LiveTelemetry.parse(op: 0xE1, payload: []))
        XCTAssertNil(LiveTelemetry.parse(op: 0xE1, payload: [0, 1]), "0 is no reading")
        XCTAssertNil(LiveTelemetry.parse(op: 0xE1, payload: [200, 1]))
    }

    func testUsbDiskFrame() {
        XCTAssertEqual(LiveTelemetry.parse(op: 0x21, payload: [1]), .usb(true))
        XCTAssertEqual(LiveTelemetry.parse(op: 0x21, payload: [0]), .usb(false))
        XCTAssertNil(LiveTelemetry.parse(op: 0x21, payload: []))
        XCTAssertNil(LiveTelemetry.parse(op: 0x24, payload: [1, 1]))
    }

    func testTheFrameAgreesWithTheDeviceInfoReadOfTheSameValues() {
        let info = CardProtocol.parseDeviceInfo([0, 0, 0, 64, 1, 0, 0] + Array("v19.29.26".utf8))
        guard case .battery(let p, let c)? = LiveTelemetry.parse(op: 0xE1, payload: [64, 1]) else { return XCTFail() }
        XCTAssertEqual(p, info?.battery)
        XCTAssertEqual(c, info?.isCharging)
    }

    func testBatteryFrameUpdatesTheRecordAndStampsIt() {
        var meta = CardMeta()
        meta.battery = 80
        meta.charging = false
        meta.firmware = "v19.29.26"
        let m = LiveTelemetry.apply(meta, .battery(percent: 41, charging: true), now: now)
        XCTAssertEqual(m.battery, 41)
        XCTAssertEqual(m.charging, true)
        XCTAssertEqual(m.batteryAt, now)
        XCTAssertEqual(m.lastSeen, now)
        XCTAssertEqual(m.firmware, "v19.29.26")
        XCTAssertTrue(LiveTelemetry.visiblyChanged(meta, m))
    }

    func testBatteryFrameWithoutChargingKeepsTheLastKnownValue() {
        var meta = CardMeta()
        meta.charging = true
        XCTAssertEqual(LiveTelemetry.apply(meta, .battery(percent: 50, charging: nil), now: now).charging, true)
    }

    func testHeartbeatUpdatesBatteryAndKeepsCharging() {
        var meta = CardMeta()
        meta.battery = 80
        meta.charging = true
        let m = LiveTelemetry.apply(meta, .heartbeat(battery: 79, recordState: 0), now: now)
        XCTAssertEqual(m.battery, 79)
        XCTAssertEqual(m.charging, true)
        XCTAssertEqual(m.batteryAt, now)
        XCTAssertEqual(LiveTelemetry.apply(meta, .heartbeat(battery: 0, recordState: 0), now: now).battery, 80, "0 is no reading")
    }

    func testUsbFrameSetsTheFlag() {
        let m = LiveTelemetry.apply(nil, .usb(true), now: now)
        XCTAssertEqual(m.usb, true)
        XCTAssertEqual(LiveTelemetry.apply(m, .usb(false), now: now).usb, false)
        XCTAssertNil(LiveTelemetry.apply(nil, .usb(true), now: now).battery)
    }

    func testRecordingStartsFromTheDurationInTheFrame() {
        let report = RecordStateReport(state: .recording, durationS: 90, filename: "20261202_120500")
        let r = LiveTelemetry.recording(previous: nil, report: report, now: now)
        XCTAssertEqual(r?.state, .recording)
        XCTAssertEqual(r?.startedAt, now.addingTimeInterval(-90))
        XCTAssertEqual(r?.filename, "20261202_120500")
    }

    func testRecordingWithoutDurationUsesTheFileNameWhenItIsPlausibleElseNow() {
        var cal = RecordingName.deviceCalendar
        cal.timeZone = TimeZone.current
        let fiveMinAgo = now.addingTimeInterval(-300)
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: fiveMinAgo)
        let name = String(format: "%04d%02d%02d_%02d%02d%02d", c.year!, c.month!, c.day!, c.hour!, c.minute!, c.second!)
        let ok = LiveTelemetry.recording(previous: nil, state: .recording, filename: name, now: now)
        XCTAssertEqual(ok?.startedAt?.timeIntervalSince1970 ?? 0, fiveMinAgo.timeIntervalSince1970, accuracy: 1)
        let old = LiveTelemetry.recording(previous: nil, state: .recording, filename: "20200101_000000", now: now)
        XCTAssertEqual(old?.startedAt, now, "a name far from now is the card's wrong clock")
        XCTAssertEqual(LiveTelemetry.recording(previous: nil, state: .recording, now: now)?.startedAt, now)
    }

    func testIdleClearsAndPausedKeepsTheStart() {
        let running = LiveRecording(state: .recording, startedAt: now.addingTimeInterval(-60), filename: "a")
        XCTAssertNil(LiveTelemetry.recording(previous: running, state: .idle, now: now))
        XCTAssertNil(LiveTelemetry.recording(previous: running, state: .unknown(7), now: now))
        let paused = LiveTelemetry.recording(previous: running, state: .paused, now: now)
        XCTAssertEqual(paused?.state, .paused)
        XCTAssertEqual(paused?.startedAt, running.startedAt)
    }

    func testAStateByteAloneKeepsARecordingThatIsAlreadyKnown() {
        let running = LiveRecording(state: .recording, startedAt: now.addingTimeInterval(-60), filename: "a")
        XCTAssertEqual(LiveTelemetry.recording(previous: running, code: 1, now: now), running)
        let fresh = LiveTelemetry.recording(previous: nil, code: 1, now: now)
        XCTAssertEqual(fresh?.startedAt, now)
        XCTAssertNil(LiveTelemetry.recording(previous: running, code: 0, now: now))
    }

    func testRecordingEnd() {
        let running = LiveRecording(state: .recording, startedAt: now, filename: nil)
        XCTAssertTrue(LiveTelemetry.recordingEnded(previous: running, now: nil))
        XCTAssertFalse(LiveTelemetry.recordingEnded(previous: nil, now: nil))
        XCTAssertFalse(LiveTelemetry.recordingEnded(previous: running, now: running))
    }

    func testTheFrameParsersLeaveTheRequestRoutingAlone() {
        // E1 stays an opcode a waiting request can receive; the parser only reads the payload.
        let payload: [UInt8] = [55, 0]
        _ = LiveTelemetry.parse(op: CardProtocol.opBattery, payload: payload)
        XCTAssertEqual(payload, [55, 0])
        XCTAssertEqual(CardProtocol.opBattery, 0xE1)
        XCTAssertEqual(CardProtocol.opUsbDisk, 0x21)
    }

    // MARK: poll scheduling

    private func inputs(_ edit: (inout StatusPolicy.Inputs) -> Void = { _ in }) -> StatusPolicy.Inputs {
        var i = StatusPolicy.Inputs(foreground: true, hasCard: true, released: false, locked: false, bluetoothReady: true,
                                    leaseFree: true, busy: false, linkOpen: true, persistentWanted: false, stuck: false)
        edit(&i)
        return i
    }

    func testReadsWhenTheLinkIsOpenInTheForeground() {
        XCTAssertEqual(StatusPolicy.decide(inputs(), lastConnectAttempt: nil, failures: 0, now: now), .read)
    }

    func testNothingInTheBackgroundOrWithoutACardOrWhenReleasedOrLocked() {
        XCTAssertEqual(StatusPolicy.decide(inputs { $0.foreground = false }, lastConnectAttempt: nil, failures: 0, now: now), .none)
        XCTAssertEqual(StatusPolicy.decide(inputs { $0.hasCard = false }, lastConnectAttempt: nil, failures: 0, now: now), .none)
        XCTAssertEqual(StatusPolicy.decide(inputs { $0.released = true; $0.linkOpen = false }, lastConnectAttempt: nil, failures: 0, now: now), .none)
        XCTAssertEqual(StatusPolicy.decide(inputs { $0.locked = true }, lastConnectAttempt: nil, failures: 0, now: now), .none)
        XCTAssertEqual(StatusPolicy.decide(inputs { $0.bluetoothReady = false; $0.linkOpen = false }, lastConnectAttempt: nil, failures: 0, now: now), .none)
    }

    func testNothingWhileAnotherOperationHasTheLinkOrTheAppIsBusy() {
        XCTAssertEqual(StatusPolicy.decide(inputs { $0.leaseFree = false }, lastConnectAttempt: nil, failures: 0, now: now), .none)
        XCTAssertEqual(StatusPolicy.decide(inputs { $0.busy = true }, lastConnectAttempt: nil, failures: 0, now: now), .none)
    }

    func testConnectsOnlyWithoutALinkAndWhenNobodyElseKeepsIt() {
        XCTAssertEqual(StatusPolicy.decide(inputs { $0.linkOpen = false }, lastConnectAttempt: nil, failures: 0, now: now), .connectThenRead)
        XCTAssertEqual(StatusPolicy.decide(inputs { $0.linkOpen = false; $0.persistentWanted = true }, lastConnectAttempt: nil, failures: 0, now: now), .none)
        XCTAssertEqual(StatusPolicy.decide(inputs { $0.linkOpen = false; $0.stuck = true }, lastConnectAttempt: nil, failures: 0, now: now), .none)
        XCTAssertEqual(StatusPolicy.decide(inputs { $0.persistentWanted = true }, lastConnectAttempt: nil, failures: 0, now: now), .read,
                       "a link the persistent loop keeps open is read like any other")
    }

    func testFailedConnectsBackOff() {
        let i = inputs { $0.linkOpen = false }
        XCTAssertEqual(StatusPolicy.decide(i, lastConnectAttempt: now.addingTimeInterval(-5), failures: 1, now: now), .none)
        XCTAssertEqual(StatusPolicy.decide(i, lastConnectAttempt: now.addingTimeInterval(-16), failures: 1, now: now), .connectThenRead)
        XCTAssertEqual(StatusPolicy.decide(i, lastConnectAttempt: now.addingTimeInterval(-200), failures: 9, now: now), .none)
        XCTAssertEqual(StatusPolicy.decide(i, lastConnectAttempt: now.addingTimeInterval(-301), failures: 9, now: now), .connectThenRead)
        XCTAssertEqual(StatusPolicy.decide(i, lastConnectAttempt: now.addingTimeInterval(-1), failures: 0, now: now), .connectThenRead)
    }

    func testReadsAreSpacedByFifteenSecondsAndStorageIsRare() {
        XCTAssertTrue(StatusPolicy.readDue(last: nil, now: now))
        XCTAssertFalse(StatusPolicy.readDue(last: now.addingTimeInterval(-14), now: now))
        XCTAssertTrue(StatusPolicy.readDue(last: now.addingTimeInterval(-15), now: now))
        let recent = now.addingTimeInterval(-60)
        XCTAssertFalse(StatusPolicy.shouldReadStorage(lastStorage: recent, recordingEnded: false, afterConnect: false, now: now))
        XCTAssertTrue(StatusPolicy.shouldReadStorage(lastStorage: recent, recordingEnded: true, afterConnect: false, now: now))
        XCTAssertTrue(StatusPolicy.shouldReadStorage(lastStorage: recent, recordingEnded: false, afterConnect: true, now: now))
        XCTAssertTrue(StatusPolicy.shouldReadStorage(lastStorage: now.addingTimeInterval(-301), recordingEnded: false, afterConnect: false, now: now))
        XCTAssertTrue(StatusPolicy.shouldReadStorage(lastStorage: nil, recordingEnded: false, afterConnect: false, now: now))
    }

    func testStatusIsTheLowestLeaseRank() {
        XCTAssertLessThan(DeviceOp.status.rank, DeviceOp.sync.rank)
        let lease = DeviceLease()
        let t = lease.tryAcquire(.status)
        XCTAssertNotNil(t)
        XCTAssertNil(lease.tryAcquire(.sync))
        XCTAssertTrue(lease.isHeld(by: .status))
    }

    func testALowBatteryFrameFeedsTheAlertPolicy() {
        let meta = LiveTelemetry.apply(nil, .battery(percent: 8, charging: false), now: now)
        let (_, alert) = LowBatteryPolicy.evaluate(BatteryAlertState(), level: meta.battery ?? 0, charging: meta.charging ?? false, usb: meta.usb ?? false)
        XCTAssertEqual(alert, LowBatteryAlert(level: 8, urgent: true))
        let charging = LiveTelemetry.apply(meta, .battery(percent: 8, charging: true), now: now)
        XCTAssertNil(LowBatteryPolicy.evaluate(BatteryAlertState(), level: 8, charging: charging.charging ?? false, usb: false).1)
    }
}
