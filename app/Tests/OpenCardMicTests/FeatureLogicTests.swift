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

    func testStartPayloadIsDecorativeAndLimitIsAppSide() {
        XCTAssertEqual(CardProtocol.encodeStartRecord(), [0x01, 0x00, 0x00])
        XCTAssertEqual(RecordingLimit.seconds(hours: 2), 7200)
        XCTAssertEqual(RecordingLimit.seconds(hours: 0), 3600)
        XCTAssertEqual(RecordingLimit.seconds(hours: 99), RecordingLimit.deviceCapSeconds)
        XCTAssertEqual(RecordingLimit.maxHours, 5)
        XCTAssertEqual(RecordingLimit.defaultHours, 2)
        XCTAssertEqual(CardProtocol.encodeStopRecord(), [0x02, 0x00])
    }

    func testRecordAndDeleteOpcodesAreGatedByScope() throws {
        let start = CardProtocol.encodeStartRecord()
        XCTAssertThrowsError(try CardProtocol.validate(start))
        XCTAssertThrowsError(try CardProtocol.validate(start, scope: .cleanup))
        XCTAssertNoThrow(try CardProtocol.validate(start, scope: .recording))
        XCTAssertNoThrow(try CardProtocol.validate([0x02, 0x00], scope: .recording))
        for bad: [UInt8] in [[0x02], [0x02, 0x01], [0x02, 0x02], [0x01], [0x01, 0x00], [0x01, 0x00, 0x0A], [0x01, 0x1C, 0x20], [0x01, 0x00, 0x00, 0x00]] {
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
        s.enabled = true
        XCTAssertTrue(s.keepAlive, "one setting: recording calls keeps the app running")
        s.enabled = false
        s.hours = 40
        s.normalize()
        XCTAssertEqual(s.limitSec, 18_000)
    }
}

final class CallBehaviourTests: XCTestCase {
    func testAppClosedWarningOnlyOnTerminationWhileRecordingAndKeptAlive() {
        XCTAssertTrue(AppClosedWarning.shouldPost(callRecordingEnabled: true, keepAliveRunning: true, terminating: true))
        XCTAssertFalse(AppClosedWarning.shouldPost(callRecordingEnabled: true, keepAliveRunning: true, terminating: false),
                       "normal suspension never warns")
        XCTAssertFalse(AppClosedWarning.shouldPost(callRecordingEnabled: false, keepAliveRunning: true, terminating: true))
        XCTAssertFalse(AppClosedWarning.shouldPost(callRecordingEnabled: true, keepAliveRunning: false, terminating: true))
    }

    func testIdleTimerIsOnlyDisabledForAForegroundFirmwareUpdate() {
        XCTAssertTrue(IdleTimerPolicy.shouldDisable(firmwareBusy: true, appPhase: .active))
        XCTAssertFalse(IdleTimerPolicy.shouldDisable(firmwareBusy: false, appPhase: .active), "done, failed or cancelled")
        XCTAssertFalse(IdleTimerPolicy.shouldDisable(firmwareBusy: true, appPhase: .background), "restored in the background")
        XCTAssertFalse(IdleTimerPolicy.shouldDisable(firmwareBusy: true, appPhase: .inactive))
    }

    func testCopyForTheClosedNotice() {
        XCTAssertEqual(Copy.Calls.closedTitle, "Call recording is off")
        XCTAssertEqual(Copy.Calls.closedBody, "OpenCardMic was closed. Open it to keep recording calls.")
    }
}

final class HapticsTests: XCTestCase {
    private let s7a = FirmwareVersion(major: 99, minor: 29, patch: 14)

    func testMask() {
        XCTAssertEqual(Haptics.mask(enabled: true), 0x03, "bit0 start, bit1 stop")
        XCTAssertEqual(Haptics.mask(enabled: false), 0)
    }

    func testOnlyLockCapableDevicesOnS7aOrNewerAreSentB0() {
        XCTAssertEqual(Haptics.decide(knowledge: .lockCapable, version: s7a), .send)
        XCTAssertEqual(Haptics.decide(knowledge: .lockCapable, version: FirmwareVersion(major: 99, minor: 30, patch: 0)), .send)
        XCTAssertEqual(Haptics.decide(knowledge: .lockCapable, version: FirmwareVersion(major: 99, minor: 29, patch: 13)), .no)
        XCTAssertEqual(Haptics.decide(knowledge: .lockCapable, version: nil), .askCapability)
        XCTAssertEqual(Haptics.decide(knowledge: .stock, version: s7a), .no, "never to a stock device")
        XCTAssertEqual(Haptics.decide(knowledge: .unknown, version: s7a), .no)
        XCTAssertEqual(Haptics.decide(knowledge: .stock, version: nil), .no)
    }

    func testCapabilityAndAcknowledgementParsing() {
        XCTAssertTrue(Haptics.supportsHaptics(capabilityReply: [1, 0x07, 8, 150]))
        XCTAssertFalse(Haptics.supportsHaptics(capabilityReply: [1, 0x06, 8, 150]), "haptics bit clear")
        XCTAssertFalse(Haptics.supportsHaptics(capabilityReply: nil), "silence is unsupported")
        XCTAssertFalse(Haptics.supportsHaptics(capabilityReply: [1]))
        XCTAssertTrue(Haptics.accepted(reply: [0x03, 0x01], mask: 0x03))
        XCTAssertFalse(Haptics.accepted(reply: [0x03, 0x00], mask: 0x03), "bad mask")
        XCTAssertFalse(Haptics.accepted(reply: nil, mask: 0x03))
    }

    func testCopy() {
        XCTAssertEqual(Copy.Haptics.toggle, "Vibrate on record start and stop")
    }
}

final class CallDetectionTests: XCTestCase {
    private let v20 = FirmwareVersion(major: 99, minor: 29, patch: 20)
    private let caps1f = DeviceCaps.parse([1, 0x1f, 4, 0x96])
    // MARK: protocol

    func testB4FramesAreExactAndSafe() {
        for scope in [CommandScope.read, .recording, .cleanup, .firmware] {
            for ok in [[0xB4], [0xB4, 0x00], [0xB4, 0x03], [0xB4, 0x05], [0xB4, 0x3C]] as [[UInt8]] {
                XCTAssertNoThrow(try CardProtocol.validate(ok, scope: scope), "\(CardProtocol.hex(ok))")
            }
            for bad in [[0xB4, 0x01], [0xB4, 0x02], [0xB4, 0x3D], [0xB4, 0xFF], [0xB4, 0x05, 0x00], [0xB5], [0xB5, 0x01, 0x02, 0x03]] as [[UInt8]] {
                XCTAssertThrowsError(try CardProtocol.validate(bad, scope: scope), "\(CardProtocol.hex(bad))")
            }
        }
        XCTAssertEqual(HeartbeatProtocol.encodeSet(seconds: 5), [0xB4, 0x05])
        XCTAssertEqual(HeartbeatProtocol.encodeQuery(), [0xB4])
    }

    func testFinalS8aFormats() {
        // B3 = b3 01 0f 04 96: heartbeat is caps bit3
        let caps = DeviceCaps.parse([0x01, 0x0F, 0x04, 0x96])
        XCTAssertEqual(caps?.heartbeat, true)
        XCTAssertEqual(caps?.maxLedDur, 0x96)
        // invalid set -> [B4, oldsecs, 00]: not a confirmation of the new value
        XCTAssertFalse(HeartbeatProtocol.confirmed(reply: [0x05, 0x00], seconds: 9))
        XCTAssertTrue(HeartbeatProtocol.confirmed(reply: [0x09, 0x01], seconds: 9))
        // seq gaps are missed beats, including across the wrap, and a new B4 set restarts at 0
        var t = HeartbeatTracker()
        XCTAssertEqual(t.observe(HeartbeatFrame(seq: 0, recState: 0, battery: 90)), 0)
        XCTAssertEqual(t.observe(HeartbeatFrame(seq: 1, recState: 0, battery: 90)), 0)
        XCTAssertEqual(t.observe(HeartbeatFrame(seq: 4, recState: 0, battery: 90)), 2)
        XCTAssertEqual(t.observe(HeartbeatFrame(seq: 255, recState: 0, battery: 90)), 250)
        XCTAssertEqual(t.observe(HeartbeatFrame(seq: 1, recState: 0, battery: 90)), 1, "0 was missed across the wrap")
        t.reset()
        XCTAssertEqual(t.observe(HeartbeatFrame(seq: 0, recState: 0, battery: 90)), 0)
    }

    func testHeartbeatFrameAndCapabilityParsing() {
        XCTAssertEqual(HeartbeatFrame.parse([7, 1, 88]), HeartbeatFrame(seq: 7, recState: 1, battery: 88))
        XCTAssertNil(HeartbeatFrame.parse([7, 1]))
        XCTAssertNil(HeartbeatFrame.parse([]))
        let caps = DeviceCaps.parse([1, 0x0F, 8, 150])
        XCTAssertEqual(caps?.heartbeat, true)
        XCTAssertEqual(caps?.haptics, true)
        XCTAssertEqual(caps?.vibrate, true)
        XCTAssertEqual(caps?.led, true)
        XCTAssertEqual(DeviceCaps.parse([1, 0x07, 8, 150])?.heartbeat, false, "bit3 clear")
        XCTAssertNil(DeviceCaps.parse(nil), "silence")
        XCTAssertNil(DeviceCaps.parse([1]))
        XCTAssertTrue(HeartbeatProtocol.confirmed(reply: [5, 1], seconds: 5))
        XCTAssertFalse(HeartbeatProtocol.confirmed(reply: [5, 0], seconds: 5), "refused")
        XCTAssertFalse(HeartbeatProtocol.confirmed(reply: [0, 1], seconds: 5), "device runs a different interval")
        XCTAssertFalse(HeartbeatProtocol.confirmed(reply: nil, seconds: 5))
    }

    // MARK: capability gating

    func testHeartbeatIsOfferedOnlyWhenTheDeviceReportsBit3() {
        XCTAssertTrue(HeartbeatPolicy.isOffered(knowledge: .lockCapable, capabilityBits: 0x18, version: v20))
        XCTAssertFalse(HeartbeatPolicy.isOffered(knowledge: .lockCapable, capabilityBits: 0x07, version: v20))
        XCTAssertFalse(HeartbeatPolicy.isOffered(knowledge: .lockCapable, capabilityBits: nil, version: v20), "never queried or silent")
        XCTAssertFalse(HeartbeatPolicy.isOffered(knowledge: .stock, capabilityBits: 0x08, version: v20))
        XCTAssertFalse(HeartbeatPolicy.isOffered(knowledge: .unknown, capabilityBits: 0x08, version: v20))
        XCTAssertTrue(CallDetectionMethod.deviceHeartbeat.isSelectable)
        XCTAssertFalse(CallDetectionMethod.ancs.isSelectable, "coming later")
        var s = CallRecordingSettings()
        s.method = .ancs
        s.normalize()
        XCTAssertEqual(s.method, .backgroundAudio, "a stored unavailable method falls back")
    }

    // MARK: method switching sends B4 correctly

    private final class FakeBeatDevice {
        var seconds: UInt8 = 0
        var sent: [[UInt8]] = []
        var refuse = false
        var silent = false
        func exchange(_ frame: [UInt8], _ reply: UInt8) async throws -> [UInt8]? {
            sent.append(frame)
            if silent { return nil }
            guard frame.count == 2 else { return [seconds, 1] }
            if refuse { return [seconds, 0] }
            seconds = frame[1]
            return [seconds, 1]
        }
    }

    private func settings(_ method: CallDetectionMethod, enabled: Bool = true, seconds: Int = 5) -> UInt8 {
        return HeartbeatPolicy.wantedSeconds(enabled: enabled, method: method, interval: seconds)
    }

    func testWantedSecondsFollowTheMethod() {
        XCTAssertEqual(settings(.deviceHeartbeat), 5)
        XCTAssertEqual(settings(.deviceHeartbeat, seconds: 1), 3, "clamped to 3...60")
        XCTAssertEqual(settings(.deviceHeartbeat, seconds: 600), 60)
        XCTAssertEqual(settings(.backgroundAudio), 0, "not heartbeat: B4 00")
        XCTAssertEqual(settings(.deviceHeartbeat, enabled: false), 0, "calls off: heartbeat off")
        XCTAssertEqual(HeartbeatInterval.label(5), "Every 5 s")
    }

    func testSwitchingMethodSendsB4ToACapableDevice() async {
        let device = FakeBeatDevice()
        let cfg = HeartbeatConfigurator(exchange: { try await device.exchange($0, $1) })
        let caps = DeviceCaps.parse([1, 0x1F, 8, 150])
        let on = await cfg.apply(knowledge: .lockCapable, caps: caps, version: v20, wanted: settings(.deviceHeartbeat, seconds: 7))
        XCTAssertEqual(on, .confirmed(7))
        XCTAssertEqual(device.seconds, 7)
        let off = await cfg.apply(knowledge: .lockCapable, caps: caps, version: v20, wanted: settings(.backgroundAudio))
        XCTAssertEqual(off, .confirmed(0))
        XCTAssertEqual(device.sent, [[0xB4, 7], [0xB4, 0]])
        for frame in device.sent { XCTAssertNoThrow(try CardProtocol.validate(frame)) }
    }

    func testB4IsNeverSentToStockOrUnsupportedDevices() async {
        let device = FakeBeatDevice()
        let cfg = HeartbeatConfigurator(exchange: { try await device.exchange($0, $1) })
        let stock = await cfg.apply(knowledge: .stock, caps: DeviceCaps.parse([1, 0x0F]), version: v20, wanted: 5)
        let unknown = await cfg.apply(knowledge: .unknown, caps: DeviceCaps.parse([1, 0x0F]), version: v20, wanted: 0)
        let noBit = await cfg.apply(knowledge: .lockCapable, caps: DeviceCaps.parse([1, 0x07]), version: v20, wanted: 0)
        let noCaps = await cfg.apply(knowledge: .lockCapable, caps: nil, version: v20, wanted: 0)
        XCTAssertEqual([stock, unknown, noBit, noCaps], [.skipped, .skipped, .skipped, .skipped])
        XCTAssertTrue(device.sent.isEmpty)
    }

    func testRefusedOrSilentB4IsNotConfirmed() async {
        let device = FakeBeatDevice()
        let cfg = HeartbeatConfigurator(exchange: { try await device.exchange($0, $1) })
        let caps = DeviceCaps.parse([1, 0x18])
        device.refuse = true
        let refused = await cfg.apply(knowledge: .lockCapable, caps: caps, version: v20, wanted: 5)
        XCTAssertEqual(refused, .unavailable, "b4 00 00 is the card declining the heartbeat")
        device.refuse = false; device.silent = true
        let silent = await cfg.apply(knowledge: .lockCapable, caps: caps, version: v20, wanted: 5)
        XCTAssertEqual(silent, .notConfirmed)
    }

    // MARK: reconcile on wake

    func testWakeStartsAStopsAndIgnoresACallShorterThanTheInterval() {
        var machine = CallRecordingMachine()
        // a call is active when the app wakes: start
        XCTAssertEqual(WakeReconcile.action(machine: &machine, enabled: true, released: false, activeCalls: 1, device: .idle), .start)
        machine.started(serial: "S", filename: "20261201_140500.asr", at: Date())
        // still on the call at the next wake: nothing
        XCTAssertEqual(WakeReconcile.action(machine: &machine, enabled: true, released: false, activeCalls: 1, device: .recording), .none)
        // the call ended before the wake: stop the recording the app started
        XCTAssertEqual(WakeReconcile.action(machine: &machine, enabled: true, released: false, activeCalls: 0, device: .recording), .stop)
        machine.finished()
        // a call that began and ended between two beats is never seen: nothing starts for it
        var other = CallRecordingMachine()
        XCTAssertEqual(WakeReconcile.action(machine: &other, enabled: true, released: false, activeCalls: 0, device: .idle), .none)
        // recording off: a ringing call does nothing
        XCTAssertEqual(WakeReconcile.action(machine: &other, enabled: false, released: false, activeCalls: 1, device: .idle), .none)
    }

    // MARK: telemetry

    func testTelemetryLineHasMethodWakeAndLatency() {
        var t = CallTelemetry()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        t.callStarted(method: .deviceHeartbeat, at: start)
        t.callStarted(method: .backgroundAudio, at: start.addingTimeInterval(1))   // a repeat is ignored
        t.woke(at: start.addingTimeInterval(3.2))
        t.woke(at: start.addingTimeInterval(9))                                      // only the first wake counts
        let line = t.recordingStarted(at: start.addingTimeInterval(3.9))
        XCTAssertNotNil(line)
        XCTAssertTrue(line!.contains("method=deviceHeartbeat"), line!)
        XCTAssertTrue(line!.contains("wake=+3.2s"), line!)
        XCTAssertTrue(line!.contains("rec=+3.9s"), line!)
        XCTAssertTrue(line!.contains("latency=3.9s"), line!)
        XCTAssertNil(t.recordingStarted(at: start.addingTimeInterval(10)), "one line per call")
        t.callEnded()
        XCTAssertFalse(t.isOpen)
        XCTAssertNil(t.recordingStarted(at: start), "nothing without a call")
    }

    func testBatterySamplingPolicy() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(BatterySamplePolicy.shouldSample(last: nil, now: now, foreground: false))
        XCTAssertTrue(BatterySamplePolicy.shouldSample(last: now, now: now, foreground: true), "every foreground")
        XCTAssertFalse(BatterySamplePolicy.shouldSample(last: now.addingTimeInterval(-3599), now: now, foreground: false))
        XCTAssertTrue(BatterySamplePolicy.shouldSample(last: now.addingTimeInterval(-3600), now: now, foreground: false))
        XCTAssertEqual(BatterySamplePolicy.line(method: .backgroundAudio, level: 0.874, charging: false),
                       "Battery sample: method=backgroundAudio level=87% charging=no")
        XCTAssertEqual(BatterySamplePolicy.line(method: .deviceHeartbeat, level: -1, charging: true),
                       "Battery sample: method=deviceHeartbeat level=unknown charging=yes")
    }

    // MARK: post-unlock sequencing (B0 / B4 are written after the link is open)

    func testPostUnlockStepsRunOnlyWhenOpenAndInOrder() async {
        var order: [String] = []
        let seq = PostUnlockSequence(steps: [{ order.append("B0") }, { order.append("B4") }])
        let early = await seq.run(isOpen: false)
        XCTAssertFalse(early)
        XCTAssertTrue(order.isEmpty, "while the link is still opening nothing is sent: the bug the review found")
        let late = await seq.run(isOpen: true)
        XCTAssertTrue(late)
        XCTAssertEqual(order, ["B0", "B4"])
    }

    func testConfigurationIsStartedAfterTheLinkIsOpenAndNotInsideOpenSession() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let candidates = [here.appendingPathComponent("../../Sources/OpenCardMic/CardSession.swift"),
                          here.appendingPathComponent("../../../app/Sources/OpenCardMic/CardSession.swift")]
        guard let url = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else { throw XCTSkip("source not found") }
        let src = try String(contentsOf: url, encoding: .utf8)
        let open = try XCTUnwrap(src.range(of: "isOpen = true\n"))
        let call = try XCTUnwrap(src.range(of: "await postUnlockConfiguration()"))
        XCTAssertTrue(open.upperBound <= call.lowerBound, "configure only after isOpen = true")
        // applyHaptics is called only from postUnlockConfiguration; applyHeartbeat from there and from the one-time
        // re-arm of a heartbeat the card refused (02) or stopped (04), which runs on an already unlocked, open link
        XCTAssertEqual(src.components(separatedBy: "await applyHaptics(").count - 1, 1)
        XCTAssertEqual(src.components(separatedBy: "await applyHeartbeat(").count - 1, 2)
        let rearm = try XCTUnwrap(src.range(of: "func rearmHeartbeatIfNeeded("))
        XCTAssertTrue(src[rearm.lowerBound...].contains("guard heartbeatRearmWanted, isOpen, lockKnowledge == .lockCapable"))
        let post = try XCTUnwrap(src.range(of: "func postUnlockConfiguration()"))
        let haptics = try XCTUnwrap(src.range(of: "await applyHaptics("))
        XCTAssertTrue(haptics.lowerBound > post.lowerBound)
    }

    func testHeartbeatFramesBypassTheThrottleButGenericUpdatesDoNot() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(WakePolicy.shouldReconcile(isHeartbeat: true, last: now, now: now), "a beat just after another update still reconciles")
        XCTAssertFalse(WakePolicy.shouldReconcile(isHeartbeat: false, last: now, now: now.addingTimeInterval(0.4)))
        XCTAssertTrue(WakePolicy.shouldReconcile(isHeartbeat: false, last: now, now: now.addingTimeInterval(1)))
        XCTAssertTrue(WakePolicy.shouldReconcile(isHeartbeat: false, last: now, now: now.addingTimeInterval(-5)), "clock moved back")
    }

    // MARK: s9a clock

    private let sofia = TimeZone(secondsFromGMT: 7200)!
    private let shanghai = TimeZone(secondsFromGMT: 28800)!
    private let noon = Date(timeIntervalSince1970: 1_796_000_000)

    func testClockFormulaFollowsTheLocalClockCapability() {
        let utc = Int(noon.timeIntervalSince1970)
        XCTAssertEqual(CardProtocol.deviceRtcEpoch(now: noon, timeZone: sofia, localClock: true), UInt32(utc + 7200), "now + offset, no shift")
        XCTAssertEqual(CardProtocol.deviceRtcEpoch(now: noon, timeZone: shanghai, localClock: true), UInt32(utc + 28800))
        XCTAssertEqual(CardProtocol.deviceRtcEpoch(now: noon, timeZone: sofia, localClock: false), UInt32(utc + 7200 - 8 * 3600), "stock keeps -8 h")
        XCTAssertEqual(CardProtocol.deviceRtcEpoch(now: noon, timeZone: sofia), CardProtocol.deviceRtcEpoch(now: noon, timeZone: sofia, localClock: false))
        XCTAssertEqual(CardProtocol.deviceRtcEpoch(now: Date(timeIntervalSince1970: 100), timeZone: sofia, localClock: true), 7300, "an early epoch is not clamped wrongly")
        XCTAssertEqual(CardProtocol.deviceRtcEpoch(now: Date(timeIntervalSince1970: 100), timeZone: sofia, localClock: false), 0, "clamped at 0 when the shift goes negative")
        // DST: the offset of that instant is used
        let sofiaTZ = TimeZone(identifier: "Europe/Sofia")!
        let summer = Date(timeIntervalSince1970: 1_783_000_000)
        XCTAssertEqual(CardProtocol.deviceRtcEpoch(now: summer, timeZone: sofiaTZ, localClock: true),
                       UInt32(1_783_000_000 + sofiaTZ.secondsFromGMT(for: summer)))
        XCTAssertTrue(DeviceCaps.parse([0x01, 0x1f, 0x04, 0x96])!.localClock)
        XCTAssertFalse(DeviceCaps.parse([0x01, 0x0f, 0x04, 0x96])!.localClock, "s8x has no local clock")
        XCTAssertTrue(DeviceCaps.parse([0x01, 0x1f, 0x04, 0x96])!.heartbeat)
    }

    private final class ClockLog { var events: [String] = [] }

    private func setter(_ k: LockKnowledge, cached: UInt8?, bits: UInt8?, log: ClockLog) -> ClockSetter {
        return ClockSetter(knowledge: k, cachedBits: cached,
                           queryCaps: { log.events.append("B3"); return bits.map { DeviceCaps(version: 1, bits: $0, maxVib: 4, maxLedDur: 0x96) } },
                           sendClock: { log.events.append("E5 local=\($0)") })
    }

    func testB3IsReadBeforeE5AndDecidesTheFormula() async throws {
        let a = ClockLog()
        let localUsed = try await setter(.lockCapable, cached: nil, bits: 0x1f, log: a).run()
        XCTAssertTrue(localUsed)
        XCTAssertEqual(a.events, ["B3", "E5 local=true"], "B3 first, then E5")
        let b = ClockLog()
        let oldUsed = try await setter(.lockCapable, cached: 0x0f, bits: 0x0f, log: b).run()
        XCTAssertFalse(oldUsed)
        XCTAssertEqual(b.events, ["B3", "E5 local=false"], "an s8x device is asked again: it may have been updated")
        let c = ClockLog()
        _ = try await setter(.lockCapable, cached: nil, bits: nil, log: c).run()
        XCTAssertEqual(c.events, ["B3", "E5 local=false"], "silent B3 falls back to the legacy formula")
    }

    func testStockAndSilentOldFirmwareAreNeverAskedB3() async throws {
        let stock = ClockLog()
        _ = try await setter(.stock, cached: nil, bits: 0x1f, log: stock).run()
        XCTAssertEqual(stock.events, ["E5 local=false"], "E5 still goes out on every connect, in the old order")
        let unknown = ClockLog()
        _ = try await setter(.unknown, cached: nil, bits: 0x1f, log: unknown).run()
        XCTAssertEqual(unknown.events, ["E5 local=false"])
        let silentBefore = ClockLog()
        _ = try await setter(.lockCapable, cached: 0, bits: 0x1f, log: silentBefore).run()
        XCTAssertEqual(silentBefore.events, ["E5 local=false"], "known to have no B3: not asked again until its version changes")
        XCTAssertTrue(ClockSetter.needsResend(usedLocal: false, nowLocal: true), "an update to s9a re-sends E5")
        XCTAssertFalse(ClockSetter.needsResend(usedLocal: true, nowLocal: true))
    }

    func testB6AllowlistShapeAndParsing() {
        for scope in [CommandScope.read, .recording, .cleanup, .firmware] {
            XCTAssertNoThrow(try CardProtocol.validate([0xB6], scope: scope))
            XCTAssertThrowsError(try CardProtocol.validate([0xB6, 0x00], scope: scope))
            XCTAssertThrowsError(try CardProtocol.validate([0xB6, 0x01, 0x02, 0x03, 0x04], scope: scope))
        }
        XCTAssertEqual(CardProtocol.parseRtc([0x6B, 0x1B, 0xEE, 0x80]), 0x6B1BEE80, "big endian like E5")
        XCTAssertNil(CardProtocol.parseRtc([0x6B, 0x1B]))
        XCTAssertNil(CardProtocol.parseRtc(nil))
        // the clock diagnostic
        let t = Date(timeIntervalSince1970: 1_796_000_000)
        let expected = UInt32(1_796_000_000 + 7200)
        XCTAssertEqual(ClockCheck.skew(deviceEpoch: expected, now: t, timeZone: TimeZone(secondsFromGMT: 7200)!), 0)
        XCTAssertFalse(ClockCheck.isOff(skew: 5))
        XCTAssertTrue(ClockCheck.isOff(skew: -6))
        XCTAssertTrue(ClockCheck.isOff(skew: 8 * 3600), "the +8 h jump seen after an update")
    }

    func testRepliesAreMatchedByTheRequestOpcodeAndNeverByAMarker() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let candidates = [here.appendingPathComponent("../../Sources/OpenCardMic"), here.appendingPathComponent("../../../app/Sources/OpenCardMic")]
        guard let dir = candidates.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("CardSession.swift").path) }) else { throw XCTSkip("source not found") }
        for name in ["CardSession.swift", "CardLock.swift", "Protocol.swift"] {
            let src = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
            XCTAssertFalse(src.contains("0xA0, 0x1F"), name)
            XCTAssertFalse(src.contains("0xA0 0x1F"), name)
        }
        let session = try String(contentsOf: dir.appendingPathComponent("CardSession.swift"), encoding: .utf8)
        XCTAssertTrue(session.contains("let op = bytes[0]"), "the opcode is data[0]")
        // F3: the app only ever sends the query and F3 00
        for ok in [[0xF3], [0xF3, 0x00]] as [[UInt8]] { XCTAssertNoThrow(try CardProtocol.validate(ok, scope: .firmware)) }
        XCTAssertThrowsError(try CardProtocol.validate([0xF3, 0x01], scope: .firmware))
        XCTAssertThrowsError(try CardProtocol.validate([0xF3, 0x00], scope: .read))
    }

    // MARK: dropped replies in the configurators

    func testB4IsAskedAgainWhenTheReplyIsLostButNotWhenRefused() async {
        final class Dev { var sent = 0; var dropFirst = true; var refuse = false }
        let d = Dev()
        let cfg = HeartbeatConfigurator(exchange: { frame, _ in
            d.sent += 1
            if d.dropFirst { d.dropFirst = false; return nil }
            return d.refuse ? [0x05, 0x00] : [frame[1], 0x01]
        })
        let caps = DeviceCaps.parse([1, 0x1f, 4, 0x96])
        let ok = await cfg.apply(knowledge: .lockCapable, caps: caps, version: v20, wanted: 7)
        XCTAssertEqual(ok, .confirmed(7))
        XCTAssertEqual(d.sent, 2, "one lost reply, one resend")
        d.sent = 0; d.refuse = true
        let refused = await cfg.apply(knowledge: .lockCapable, caps: caps, version: v20, wanted: 7)
        XCTAssertEqual(refused, .notConfirmed)
        XCTAssertEqual(d.sent, 1, "an explicit refusal is not repeated")
        d.sent = 0; d.refuse = false
        let silent = HeartbeatConfigurator(exchange: { _, _ in d.sent += 1; return nil })
        let none = await silent.apply(knowledge: .lockCapable, caps: caps, version: v20, wanted: 7)
        XCTAssertEqual(none, .notConfirmed)
        XCTAssertEqual(d.sent, 2, "bounded")
    }

    func testTheApplyTriggerIsNeverRetriedAndAMissingFinalizeReplySendsNoE6() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let candidates = [here.appendingPathComponent("../../Sources/OpenCardMic"), here.appendingPathComponent("../../../app/Sources/OpenCardMic")]
        guard let dir = candidates.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("CardSession.swift").path) }) else { throw XCTSkip("source not found") }
        let session = try String(contentsOf: dir.appendingPathComponent("CardSession.swift"), encoding: .utf8)
        let a = try XCTUnwrap(session.range(of: "func otaTrigger("))
        let body = String(session[a.lowerBound...].prefix(700))
        XCTAssertFalse(body.contains("firstReply"), "E6 is sent once")
        XCTAssertEqual(session.components(separatedBy: "encodeOtaTrigger").count - 1, 1, "one send site for E6")
        let fa = try XCTUnwrap(session.range(of: "func otaFinalize()"))
        XCTAssertFalse(String(session[fa.lowerBound...].prefix(500)).contains("firstReply"), "F6 02 is sent once")
        let installer = try String(contentsOf: dir.appendingPathComponent("FirmwareInstaller.swift"), encoding: .utf8)
        XCTAssertTrue(installer.contains("if matches == true { break }"), "E6 only follows a verified F6 02")
        XCTAssertEqual(session.components(separatedBy: "ReplyRetry.firstReply").count - 1 >= 6, true)
    }

    // MARK: heartbeat safety gate (s8a/s8b can hang while the heartbeat runs)

    func testHeartbeatNeedsBit3AndBit4AndFirmware99_29_20() async {
        final class Dev { var sent: [[UInt8]] = [] }
        func run(caps bits: UInt8, version: FirmwareVersion?, wanted: UInt8) async -> (HeartbeatConfigurator.Outcome, [[UInt8]]) {
            let d = Dev()
            let cfg = HeartbeatConfigurator(exchange: { frame, _ in d.sent.append(frame); return [frame[1], 1] })
            let o = await cfg.apply(knowledge: .lockCapable, caps: DeviceCaps(version: 1, bits: bits, maxVib: 4, maxLedDur: 0x96),
                                    version: version, wanted: wanted)
            return (o, d.sent)
        }
        let s8b = await run(caps: 0x0f, version: FirmwareVersion(major: 99, minor: 29, patch: 17), wanted: 5)
        XCTAssertEqual(s8b.0, .skipped); XCTAssertTrue(s8b.1.isEmpty, "s8b-like caps 0x0f: no B4")
        let s8bOff = await run(caps: 0x0f, version: FirmwareVersion(major: 99, minor: 29, patch: 17), wanted: 0)
        XCTAssertTrue(s8bOff.1.isEmpty, "B4 00 is skipped too on unsupported firmware")
        let s9b = await run(caps: 0x1f, version: FirmwareVersion(major: 99, minor: 29, patch: 19), wanted: 5)
        XCTAssertTrue(s9b.1.isEmpty, "v99.29.19 with caps 0x1f: no B4")
        let unknownVersion = await run(caps: 0x1f, version: nil, wanted: 5)
        XCTAssertTrue(unknownVersion.1.isEmpty, "an unparseable version counts as too old")
        let ok = await run(caps: 0x1f, version: v20, wanted: 5)
        XCTAssertEqual(ok.0, .confirmed(5)); XCTAssertEqual(ok.1, [[0xB4, 5]], "v99.29.20 with 0x1f: allowed")
        let newer = await run(caps: 0x1f, version: FirmwareVersion(major: 99, minor: 30, patch: 0), wanted: 0)
        XCTAssertEqual(newer.1, [[0xB4, 0]])
        let bit4Only = await run(caps: 0x10, version: v20, wanted: 5)
        XCTAssertTrue(bit4Only.1.isEmpty, "bit3 is required too")
        // the Settings row follows the same rule
        XCTAssertFalse(HeartbeatPolicy.isOffered(knowledge: .lockCapable, capabilityBits: 0x0f, version: v20))
        XCTAssertFalse(HeartbeatPolicy.isOffered(knowledge: .lockCapable, capabilityBits: 0x1f, version: FirmwareVersion(major: 99, minor: 29, patch: 19)))
        XCTAssertFalse(HeartbeatPolicy.isOffered(knowledge: .lockCapable, capabilityBits: 0x1f, version: nil))
        XCTAssertTrue(HeartbeatPolicy.isOffered(knowledge: .lockCapable, capabilityBits: 0x1f, version: v20))
    }

    func testKeepAliveOnlyForTheAudioMethodAndCopy() {
        var s = CallRecordingSettings()
        s.enabled = true
        XCTAssertTrue(s.keepAlive)
        s.method = .deviceHeartbeat
        XCTAssertFalse(s.keepAlive, "no silent audio for the heartbeat method")
        XCTAssertTrue(s.backgroundServiceActive)
        s.enabled = false
        XCTAssertFalse(s.backgroundServiceActive)
        XCTAssertEqual(Copy.Detection.needsFirmware, "Needs newer device firmware")
        XCTAssertEqual(Copy.Detection.comingLater, "Coming later")
        XCTAssertEqual(CallDetectionMethod.backgroundAudio.title, "Background audio")
        XCTAssertEqual(CallDetectionMethod.deviceHeartbeat.title, "Device heartbeat")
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
        return CleanupInput(settings: CleanupSettings(enabled: true),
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
    }

    func testNoComputerDownloadIsRequired() {
        XCTAssertEqual(eval { $0.status = self.status(dl: 0, pr: 0) }, .eligible)
        XCTAssertEqual(eval { $0.status = self.status(dl: 0, pr: 1) }, .eligible)
    }

    func testOldRecordingsWithoutReceiptShaAreNeverEligible() {
        XCTAssertEqual(eval { $0.receipt = CleanupReceipt(serial: "A", name: self.recName, size: 100, sha256: nil) }, .blocked(.noReceiptSha))
    }

    func testBatchAbortClassification() {
        XCTAssertTrue(CleanupReason.serverShaMismatch.abortsBatch)
        XCTAssertTrue(CleanupReason.statusUnavailable.abortsBatch)
        XCTAssertTrue(CleanupReason.deviceNotIdle.abortsBatch)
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

final class CallCountingTests: XCTestCase {
    func testOutgoingCountsBeforeConnected() {
        XCTAssertTrue(CallCounting.counts(outgoing: true, connected: false, ended: false))
        XCTAssertTrue(CallCounting.counts(outgoing: true, connected: true, ended: false))
        XCTAssertFalse(CallCounting.counts(outgoing: true, connected: false, ended: true))
    }

    func testIncomingCountsFromRinging() {
        XCTAssertTrue(CallCounting.counts(outgoing: false, connected: false, ended: false))
        XCTAssertTrue(CallCounting.counts(outgoing: false, connected: true, ended: false))
        XCTAssertFalse(CallCounting.counts(outgoing: false, connected: true, ended: true))
        XCTAssertFalse(CallCounting.counts(outgoing: false, connected: false, ended: true))
    }

    func testMissedCallDecision() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let end = t0.addingTimeInterval(20)
        let missed = CallInfo(direction: .incoming, callStartedAt: t0, callEndedAt: end, calls: 1, answered: false)
        XCTAssertTrue(MissedCallPolicy.shouldDelete(missed, filename: "20261202111102.asr"))
        XCTAssertTrue(MissedCallPolicy.shouldDelete(missed, filename: "/dir/20261202111102.asr"))
        XCTAssertFalse(MissedCallPolicy.shouldDelete(missed, filename: nil))
        XCTAssertFalse(MissedCallPolicy.shouldDelete(missed, filename: ""))
        XCTAssertFalse(MissedCallPolicy.shouldDelete(nil, filename: "a.asr"))
        var answered = missed
        answered.answered = true
        XCTAssertFalse(MissedCallPolicy.shouldDelete(answered, filename: "a.asr"))
        var ongoing = missed
        ongoing.callEndedAt = nil
        XCTAssertFalse(MissedCallPolicy.shouldDelete(ongoing, filename: "a.asr"))
        var outgoing = missed
        outgoing.direction = .outgoing
        XCTAssertFalse(MissedCallPolicy.shouldDelete(outgoing, filename: "a.asr"))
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

final class SafetyLimitAndDeviceStopTests: XCTestCase {
    private func app(started: TimeInterval = 0, limit: Int? = 7200, name: String? = "20261201_140500.asr") -> AppRecording {
        return AppRecording(serial: "A", filename: name, startedAt: Date(timeIntervalSince1970: started), limitSec: limit)
    }

    func testDeadlineDecision() {
        let a = app()
        XCTAssertFalse(LimitClock.isExpired(a, now: Date(timeIntervalSince1970: 7199), fallbackLimitSec: 100))
        XCTAssertTrue(LimitClock.isExpired(a, now: Date(timeIntervalSince1970: 7200), fallbackLimitSec: 100))
        let legacy = app(limit: nil)
        XCTAssertTrue(LimitClock.isExpired(legacy, now: Date(timeIntervalSince1970: 100), fallbackLimitSec: 100))
        XCTAssertEqual(LimitClock.secondsUntilNextCheck(a, now: Date(timeIntervalSince1970: 0), fallbackLimitSec: 0), 60)
        XCTAssertEqual(LimitClock.secondsUntilNextCheck(a, now: Date(timeIntervalSince1970: 7190), fallbackLimitSec: 0), 10)
        XCTAssertEqual(LimitClock.secondsUntilNextCheck(a, now: Date(timeIntervalSince1970: 9000), fallbackLimitSec: 0), 1)
    }

    func testExpiredLimitStopsEvenWhileACallIsActiveOrAfterDisabling() {
        var m = CallRecordingMachine(app: app())
        XCTAssertTrue(m.needsDeviceState(enabled: true, released: false, activeCalls: 1, limitExpired: true))
        XCTAssertEqual(m.decide(enabled: true, released: false, activeCalls: 1, device: .recording, limitExpired: true), .stop)
        var n = CallRecordingMachine(app: app())
        XCTAssertEqual(n.decide(enabled: false, released: false, activeCalls: 0, device: .recording, limitExpired: true), .stop)
        var live = CallRecordingMachine(app: app())
        XCTAssertEqual(live.decide(enabled: true, released: false, activeCalls: 1, device: .recording, limitExpired: false), .none)
        var idle = CallRecordingMachine(app: app())
        XCTAssertEqual(idle.decide(enabled: true, released: false, activeCalls: 1, device: .idle, limitExpired: true), .forget)
        var rel = CallRecordingMachine(app: app())
        XCTAssertEqual(rel.decide(enabled: true, released: true, activeCalls: 1, device: nil, limitExpired: true), .forget)
        var unknown = CallRecordingMachine(app: app())
        XCTAssertEqual(unknown.decide(enabled: true, released: false, activeCalls: 1, device: nil, limitExpired: true), .none)
        var none = CallRecordingMachine()
        XCTAssertEqual(none.decide(enabled: true, released: false, activeCalls: 0, device: .recording, limitExpired: true), .none)
    }

    func testStartedStoresTheLimit() {
        var m = CallRecordingMachine()
        m.started(serial: "A", filename: "x", at: Date(timeIntervalSince1970: 5), limitSec: 3600)
        XCTAssertEqual(m.app?.limitSec, 3600)
        let old = Data("{\"serial\":\"A\",\"startedAt\":5}".utf8)
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        XCTAssertNil(try? dec.decode(AppRecording.self, from: old).limitSec)
    }

    func testUnsolicitedStopNotice() {
        let payload: [UInt8] = [0x01, 0x00] + Array("20261201_140500.asr".utf8)
        let n = CardProtocol.parseRecordingStoppedNotice(payload)
        XCTAssertEqual(n?.filename, "20261201_140500.asr")
        XCTAssertEqual(n?.state, .idle)
        XCTAssertNil(CardProtocol.parseRecordingStoppedNotice([0x00, 0x01]))
        XCTAssertNil(CardProtocol.parseRecordingStoppedNotice([]))
    }

    func testDeviceStopClearsOnlyTheAppStartedRecording() {
        var m = CallRecordingMachine(app: app())
        XCTAssertFalse(m.deviceStopped(filename: "20261201_150000.asr"))
        XCTAssertNotNil(m.app)
        XCTAssertTrue(m.deviceStopped(filename: "20261201_140500.asr"))
        XCTAssertNil(m.app)
        var noName = CallRecordingMachine(app: app(name: nil))
        XCTAssertTrue(noName.deviceStopped(filename: "20261201_140500.asr"))
        var user = CallRecordingMachine()
        XCTAssertFalse(user.deviceStopped(filename: "20261201_140500.asr"))
        var anyName = CallRecordingMachine(app: app())
        XCTAssertTrue(anyName.deviceStopped(filename: nil))
    }

    func testStopJudgementHandlesNoReplyAndRefusal() {
        let ok = StopRecordReply(ok: true, durationS: 3, filename: nil)
        let refused = StopRecordReply(ok: false, durationS: nil, filename: nil)
        XCTAssertEqual(RecordStopJudge.judge(reply: ok, stateAfter: nil), .stopped)
        XCTAssertEqual(RecordStopJudge.judge(reply: nil, stateAfter: .idle), .stopped)
        XCTAssertEqual(RecordStopJudge.judge(reply: nil, stateAfter: .recording), .stillRecording)
        XCTAssertEqual(RecordStopJudge.judge(reply: nil, stateAfter: nil), .unknown)
        XCTAssertEqual(RecordStopJudge.judge(reply: refused, stateAfter: .recording), .refused)
        XCTAssertEqual(RecordStopJudge.judge(reply: refused, stateAfter: .idle), .stopped)
        XCTAssertEqual(RecordStopJudge.judge(reply: refused, stateAfter: nil), .refused)
        XCTAssertEqual(CardProtocol.parseStopReply([0x00, 0x00])?.ok, false)
    }
}

final class DangerousOpcodeTests: XCTestCase {
    func testNoDangerousFrameIsEverAllowedInAnyScope() {
        let dangerous: [[UInt8]] = [
            [0x09], [0xFA], [0xFA, 0x00], [0xFA, 0xF0], [0xE9], [0xE9, 0x00], [0xE9, 0xAA], [0xE9, 0xFF],
            [0x1D], [0xF8], [0xF8, 0x00], [0xF8, 0x01, 0x01], [0xF8, 0x02, 0x01], [0xE6], [0xE6, 0x01], [0xE6, 0x03],
            [0xF6], [0xF6, 0x00], [0xF6, 0x03], [0x07], [0x07, 0x10], [0x0B], [0x0B, 0x00], [0x0B, 0x02], [0x0B, 0x01, 0x00],
            [0x0F], [0x0F, 0x01, 0x01], [0xB4, 0x01], [0xB4, 0x02], [0xB4, 0x3D], [0xB4, 0xFF], [0xB5], [0xB5, 0x01], [0xE4], [0xE4, 0x00], [0xE4, 0x01], [0xE4, 0x02], [0xEA], [0xEA, 0x01], [0xF7], [0xF7, 0x01],
            [0xF3], [0xF3, 0x00], [0xF3, 0x01], [0xF0], [0xF0, 0x41], [0xF1], [0xF1, 0x41], [0xF9], [0xF9, 0x02], [0xFB], [0xFD], [0xFF], [0xFC],
            [0x06, 0x01, 0x41], [0x08], [0x08, 0x01]
        ]
        for frame in dangerous {
            for scope in [CommandScope.read, .recording, .cleanup] {
                XCTAssertThrowsError(try CardProtocol.validate(frame, scope: scope), "\(CardProtocol.hex(frame)) \(scope)")
            }
        }
        XCTAssertNoThrow(try CardProtocol.validate([0x0B, 0x01]))
    }

    func testEveryOpcodeOnlyPassesWithItsAllowlistedShape() {
        var allowed = Set<String>()
        for op in 0...255 {
            for payload in [[], [0x00], [0x01], [0x00, 0x00], [0x01, 0x00]] as [[UInt8]] {
                for scope in [CommandScope.read, .recording, .cleanup, .firmware] {
                    if (try? CardProtocol.validate([UInt8(op)] + payload, scope: scope)) != nil {
                        allowed.insert(String(format: "%02X", op))
                    }
                }
            }
        }
        XCTAssertTrue(allowed.isSubset(of: ["01", "02", "03", "04", "0A", "0B", "24", "A3", "A8", "0D", "0E", "AF", "B0", "B1", "B3", "B4", "B6", "B7", "B8", "E1", "E4", "E6", "E8", "F3"]), "\(allowed.sorted())")
    }

    func testSwitchOffFramesAreFirmwareScopeOnlyAndOnlyOffOrQuery() {
        for op: UInt8 in [0xE4, 0xF3] {
            for frame in [[op], [op, 0x00]] {
                XCTAssertNoThrow(try CardProtocol.validate(frame, scope: .firmware))
                for scope in [CommandScope.read, .recording, .cleanup, .lock] {
                    XCTAssertThrowsError(try CardProtocol.validate(frame, scope: scope))
                }
            }
            for bad in [[op, 0x01], [op, 0x02], [op, 0x00, 0x00], [op, 0xFF]] as [[UInt8]] {
                XCTAssertThrowsError(try CardProtocol.validate(bad, scope: .firmware))
            }
        }
        XCTAssertEqual(CardProtocol.encodeSwitchOff(CardProtocol.opUsbMode), [0xE4, 0x00])
        XCTAssertEqual(CardProtocol.encodeSwitchOff(CardProtocol.opWifiMode), [0xF3, 0x00])
        XCTAssertEqual(CardProtocol.encodeSwitchQuery(CardProtocol.opUsbMode), [0xE4])
    }

    func testHapticsFramesAreExactAndSafe() {
        for scope in [CommandScope.read, .recording, .cleanup, .firmware] {
            for ok in [[0xB0], [0xB0, 0x00], [0xB0, 0x01], [0xB0, 0x02], [0xB0, 0x03], [0xB3]] as [[UInt8]] {
                XCTAssertNoThrow(try CardProtocol.validate(ok, scope: scope), "\(CardProtocol.hex(ok)) \(scope)")
            }
            for bad in [[0xB0, 0x04], [0xB0, 0xFF], [0xB0, 0x01, 0x00], [0xB3, 0x00], [0xB1], [0xB1, 0x04], [0xB2], [0xB2, 0, 0, 0xFF]] as [[UInt8]] {
                XCTAssertThrowsError(try CardProtocol.validate(bad, scope: scope), "\(CardProtocol.hex(bad))")
            }
        }
    }

    func testOnlyTheFirmwareInstallerApiWritesToTheOtaCharacteristic() throws {
        let fm = FileManager.default
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let candidates = [here.appendingPathComponent("../../Sources/OpenCardMic/CardSession.swift"),
                          here.appendingPathComponent("../../../app/Sources/OpenCardMic/CardSession.swift")]
        guard let url = candidates.first(where: { fm.fileExists(atPath: $0.path) }) else { throw XCTSkip("source not found") }
        let src = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(src.contains("char(5)"))
        XCTAssertFalse(src.lowercased().contains("6e400005"))
        XCTAssertFalse(src.contains("char(1)"))
        XCTAssertEqual(src.components(separatedBy: "writeValue(").count - 1, 3)
        XCTAssertEqual(src.components(separatedBy: "chars[CardProtocol.otaDataCharacteristic]").count - 1, 1)
        XCTAssertEqual(src.components(separatedBy: "chars[CardProtocol.char(3)]").count - 1, 1)
    }
}

final class LowBatteryTests: XCTestCase {
    private func run(_ levels: [Int], charging: Bool = false, usb: Bool = false, from start: BatteryAlertState = BatteryAlertState()) -> (BatteryAlertState, [LowBatteryAlert]) {
        var st = start
        var out: [LowBatteryAlert] = []
        for l in levels {
            let (n, a) = LowBatteryPolicy.evaluate(st, level: l, charging: charging, usb: usb)
            st = n
            if let a = a { out.append(a) }
        }
        return (st, out)
    }

    func testFiresOnceBelow20AndOnceMoreBelow10() {
        let (_, alerts) = run([30, 21, 19, 18, 17, 12, 11, 9, 8, 5, 4])
        XCTAssertEqual(alerts, [LowBatteryAlert(level: 19, urgent: false), LowBatteryAlert(level: 9, urgent: true)])
        XCTAssertEqual(LowBatteryPolicy.body(alerts[0]), "Your recording device is at 19%. Charge it soon so calls keep recording.")
        XCTAssertEqual(LowBatteryPolicy.body(alerts[1]), "Your recording device is at 9%. Charge it now so calls keep recording.")
        XCTAssertEqual(LowBatteryPolicy.title(alerts[0]), "Recording device battery low")
    }

    func testExactlyTwentyDoesNotFireAndAFirstReadingUnderTenFiresOnlyTheUrgentOne() {
        XCTAssertTrue(run([20, 25]).1.isEmpty)
        let (st, a) = run([8, 7, 18])
        XCTAssertEqual(a, [LowBatteryAlert(level: 8, urgent: true)], "no second, softer alert after the urgent one")
        XCTAssertTrue(st.firedBelow10 && st.firedBelow20)
    }

    func testRearmsOnlyAfterTheBatteryWasAbove25() {
        var (st, a) = run([19])
        XCTAssertEqual(a.count, 1)
        (st, a) = run([25, 22, 19], from: st)
        XCTAssertTrue(a.isEmpty, "25 is not above 25: still fired")
        (st, a) = run([26, 19], from: st)
        XCTAssertEqual(a, [LowBatteryAlert(level: 19, urgent: false)], "re-armed after >25")
        (st, a) = run([60, 9, 19, 9], from: st)
        XCTAssertEqual(a, [LowBatteryAlert(level: 9, urgent: true)])
    }

    func testChargingUsbAndImplausibleReadingsNeverAlert() {
        XCTAssertTrue(run([15, 8], charging: true).1.isEmpty)
        XCTAssertTrue(run([15, 8], usb: true).1.isEmpty)
        XCTAssertTrue(run([0, 101, 255, -1]).1.isEmpty, "0 is no reading")
        XCTAssertFalse(LowBatteryPolicy.plausible(0))
        XCTAssertTrue(LowBatteryPolicy.plausible(1))
        XCTAssertTrue(LowBatteryPolicy.plausible(100))
        // a reading while charging above 25 still re-arms
        let fired = BatteryAlertState(firedBelow20: true, firedBelow10: true)
        let (n, _) = LowBatteryPolicy.evaluate(fired, level: 40, charging: true, usb: false)
        XCTAssertEqual(n, BatteryAlertState())
        // low while charging leaves the state alone
        let (m, _) = LowBatteryPolicy.evaluate(fired, level: 12, charging: true, usb: false)
        XCTAssertEqual(m, fired)
    }

    func testStatePersistsPerSerialAndSurvivesEncoding() throws {
        var store = BatteryAlertStore()
        store.states["A"] = BatteryAlertState(firedBelow20: true, firedBelow10: false)
        let data = try JSONEncoder().encode(store)
        let back = try JSONDecoder().decode(BatteryAlertStore.self, from: data)
        XCTAssertEqual(back.state("A").firedBelow20, true)
        XCTAssertEqual(back.state("B"), BatteryAlertState(), "another device is independent")
        // a relaunch with A's state does not repeat the alert
        let (_, a) = LowBatteryPolicy.evaluate(back.state("A"), level: 17, charging: false, usb: false)
        XCTAssertNil(a)
        let (_, b) = LowBatteryPolicy.evaluate(back.state("B"), level: 17, charging: false, usb: false)
        XCTAssertNotNil(b)
    }

    func testHeartbeatAndInfoReadingsFeedTheLogic() {
        // B5 b5 <seq> <rec> <batt>
        let beat = HeartbeatFrame.parse([3, 1, 17])
        XCTAssertEqual(beat?.battery, 17)
        let (_, a) = LowBatteryPolicy.evaluate(BatteryAlertState(), level: Int(beat!.battery), charging: false, usb: false)
        XCTAssertEqual(a, LowBatteryAlert(level: 17, urgent: false))
        // 24: [wifi][usb][rec][batt][charging]...
        let info = CardProtocol.parseDeviceInfo([0, 0, 0, 18, 0, 2, 4] + Array("v99.29.20".utf8))
        XCTAssertEqual(info?.battery, 18)
        XCTAssertEqual(info?.isCharging, false)
        let onCharger = CardProtocol.parseDeviceInfo([0, 0, 0, 18, 1, 2, 4] + Array("v99.29.20".utf8))
        XCTAssertEqual(onCharger?.isCharging, true)
        let usb = CardProtocol.parseDeviceInfo([0, 1, 0, 18, 0, 2, 4] + Array("v99.29.20".utf8))
        XCTAssertEqual(usb?.usbOn, true)
        let (_, none) = LowBatteryPolicy.evaluate(BatteryAlertState(), level: info!.battery, charging: onCharger!.isCharging, usb: usb!.usbOn)
        XCTAssertNil(none)
    }

    func testChargeMemoryCoversHeartbeatsForFifteenMinutes() {
        var m = ChargeMemory()
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(m.chargingNow(at: t))
        m.note(charging: true, at: t)
        XCTAssertTrue(m.chargingNow(at: t.addingTimeInterval(600)))
        XCTAssertFalse(m.chargingNow(at: t.addingTimeInterval(901)))
        m.note(charging: false, at: t)
        XCTAssertFalse(m.chargingNow(at: t.addingTimeInterval(10)))
    }

    func testPollingOnlyInBackgroundAudioModeAndOnlyWhenIdle() {
        func poll(rec: Bool = true, _ method: CallDetectionMethod = .backgroundAudio, alerts: Bool = true, open: Bool = true,
                  free: Bool = true, fw: Bool = false, limited: Bool = false, call: Bool = false) -> Bool {
            return BatteryPollPolicy.shouldPoll(callRecording: rec, method: method, alertsOn: alerts, linkOpen: open, leaseFree: free,
                                                firmwareBusy: fw, limited: limited, callActive: call)
        }
        XCTAssertTrue(poll())
        XCTAssertFalse(poll(.deviceHeartbeat), "the heartbeat carries the battery already")
        XCTAssertFalse(poll(.ancs))
        XCTAssertFalse(poll(rec: false))
        XCTAssertFalse(poll(alerts: false))
        XCTAssertFalse(poll(open: false))
        XCTAssertFalse(poll(free: false), "never interrupts a sync, a call or a transfer")
        XCTAssertFalse(poll(fw: true), "never during an update")
        XCTAssertFalse(poll(limited: true))
        XCTAssertFalse(poll(call: true))
        XCTAssertEqual(BatteryPollPolicy.interval, 300)
    }

    func testCopy() {
        XCTAssertEqual(Copy.LowBattery.toggle, "Low battery alerts")
    }
}

final class LiveAudioTests: XCTestCase {
    private func packet(_ n: Int) -> [UInt8] { return [UInt8](repeating: UInt8(n & 0xFF), count: LiveAudio.packetBytes) }

    // MARK: packet reassembly

    func testPacketsAreReassembledAcrossOddNotificationSizes() {
        let packets = (0..<12).map { packet($0 + 1) }
        let stream = packets.flatMap { $0 }
        for sizes in [[1], [7], [79], [81], [3, 160, 17], [243], [20, 20, 20, 20], [1000]] {
            var assembler = LivePacketAssembler()
            var out: [[UInt8]] = []
            var pos = 0
            var i = 0
            while pos < stream.count {
                let n = min(sizes[i % sizes.count], stream.count - pos)
                out.append(contentsOf: assembler.push(Array(stream[pos..<(pos + n)])))
                XCTAssertLessThan(assembler.pendingBytes, LiveAudio.packetBytes, "a partial packet is only carried, never forwarded")
                pos += n; i += 1
            }
            XCTAssertEqual(out, packets, "sizes \(sizes)")
            XCTAssertEqual(assembler.pendingBytes, 0)
        }
    }

    func testPartialDataIsNeverForwardedAndResetDropsTheRemainder() {
        var a = LivePacketAssembler()
        XCTAssertTrue(a.push(Array(packet(1).prefix(79))).isEmpty)
        XCTAssertEqual(a.pendingBytes, 79)
        a.reset()
        XCTAssertEqual(a.pendingBytes, 0)
        XCTAssertEqual(a.push(packet(2)), [packet(2)], "after a reset a new recording starts on a boundary")
        XCTAssertEqual(a.push(packet(3) + packet(4) + [9, 9]).count, 2)
        XCTAssertEqual(a.pendingBytes, 2)
    }

    // MARK: frames and sequence numbers

    func testFrameIsBigEndianSeqPlusWholePackets() {
        let f = LiveFrame.encode(seq: 0x01020304, packets: [packet(1), packet(2)])!
        XCTAssertEqual(Array(f.prefix(4)), [1, 2, 3, 4])
        XCTAssertEqual(f.count, 4 + 160)
        XCTAssertNil(LiveFrame.encode(seq: 0, packets: []))
        XCTAssertNil(LiveFrame.encode(seq: 0, packets: [[1, 2, 3]]), "only whole 80-byte packets")
        let big = LiveFrame.frames(firstSeq: 10, packets: (0..<1200).map { packet($0) })
        XCTAssertEqual(big.count, 3)
        XCTAssertEqual(Array(big[1].prefix(4)), [0, 0, 0x01, 0xFE], "seq 510 continues after the first 500")
        XCTAssertEqual(Array(big[2].prefix(4)), [0, 0, 0x03, 0xF2], "seq 1010")
    }

    func testSequenceNumbersIncrementPerPacketEvenWhenTheSocketWasDown() {
        var s = LiveSessionState(startedAt: Date())
        XCTAssertEqual(s.take(3), 0)
        XCTAssertEqual(s.take(2), 3, "continues after the previous batch")
        XCTAssertEqual(s.take(1), 5)
        XCTAssertEqual(s.nextSeq, 6)
    }

    // MARK: messages

    private func obj(_ text: String) -> [String: Any] {
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    func testStartEndAndMetaMessageShapes() {
        let utc = TimeZone(identifier: "UTC")!
        var cal = Calendar(identifier: .gregorian); cal.timeZone = utc
        let at = Date(timeIntervalSince1970: 1_796_207_400)   // 2026-12-02T10:30:00Z
        let start = obj(LiveMessages.start(sessionID: "5d0f2d6e-1111-4222-8333-444455556666", serial: "RP300000A0000001",
                                           startedAt: at, call: nil, timeZone: utc, calendar: cal))
        XCTAssertEqual(Set(start.keys), ["type", "session_id", "device_serial", "started_at", "codec", "sample_rate", "channels",
                                         "frame_ms", "packet_bytes", "recording_name"])
        XCTAssertEqual(start["type"] as? String, "start")
        XCTAssertEqual(start["codec"] as? String, "opus")
        XCTAssertEqual(start["sample_rate"] as? Int, 16000)
        XCTAssertEqual(start["channels"] as? Int, 2)
        XCTAssertEqual(start["frame_ms"] as? Int, 20)
        XCTAssertEqual(start["packet_bytes"] as? Int, 80)
        XCTAssertEqual(start["started_at"] as? String, "2026-12-02T10:30:00Z")
        XCTAssertEqual(start["recording_name"] as? String, "20261202_103000", "the phone's local time, no extension")
        let ended = CallInfo(direction: .incoming, callStartedAt: at, callEndedAt: at.addingTimeInterval(278), calls: 1)
        let call = LiveMessages.callObject(ended)
        XCTAssertEqual(call?["duration_sec"] as? Int, 278)
        XCTAssertEqual(call?["trigger"] as? String, "call")
        XCTAssertNil(LiveMessages.callObject(CallInfo(direction: .incoming, callStartedAt: at, callEndedAt: nil)), "not before the call ended")
        let end = obj(LiveMessages.end(reason: "stopped", call: call))
        XCTAssertEqual(end["type"] as? String, "end")
        XCTAssertEqual(end["reason"] as? String, "stopped")
        XCTAssertNotNil(end["call"])
        XCTAssertNil(obj(LiveMessages.end(reason: "stopped", call: nil))["call"])
        let meta = obj(LiveMessages.meta(call: call, cardFilename: "20261202_103000.asr"))
        XCTAssertEqual(meta["type"] as? String, "meta")
        XCTAssertEqual(meta["card_filename"] as? String, "20261202_103000.asr")
        XCTAssertEqual(LiveMessages.parseReady(#"{"type":"ready","session_id":"x","resumed":true,"next_seq":42,"recording_name":"20261202_103000-live.asr"}"#),
                       LiveMessages.Ready(resumed: true, nextSeq: 42, recordingName: "20261202_103000-live.asr"))
        XCTAssertNil(LiveMessages.parseReady(#"{"type":"error","code":"busy"}"#))
        XCTAssertEqual(LiveMessages.parseError(#"{"type":"error","code":"session_ended","detail":"x"}"#), "session_ended")
    }

    // MARK: resume

    func testASessionResumesWithTheSameIdOnlyWithin60SecondsOfTheDrop() {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        var s = LiveSessionState(id: "abc", startedAt: t)
        s.markConnected(at: t, serverNextSeq: 0, name: "20261202_103000-live.asr")
        _ = s.take(50)
        s.markDisconnected(at: t.addingTimeInterval(10))
        XCTAssertTrue(s.canResume(now: t.addingTimeInterval(10 + 59)))
        XCTAssertFalse(s.canResume(now: t.addingTimeInterval(10 + 61)), "the server finalises it: a new session follows")
        XCTAssertEqual(s.id, "abc")
        s.markConnected(at: t.addingTimeInterval(20), serverNextSeq: 50, name: nil)
        XCTAssertEqual(s.take(5), 50, "after the resume the counter carries on; the audio lost meanwhile is the gap")
        s.markEnded()
        XCTAssertFalse(s.canResume(now: t), "an ended session never resumes")
        XCTAssertEqual(LiveReconnect.delay(attempt: 1), 1)
        XCTAssertEqual(LiveReconnect.delay(attempt: 3), 4)
        XCTAssertEqual(LiveReconnect.delay(attempt: 9), 5)
    }

    func testSilenceEndsARecording() {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(LiveSilencePolicy.isOver(lastPacket: nil, now: t))
        XCTAssertFalse(LiveSilencePolicy.isOver(lastPacket: t, now: t.addingTimeInterval(9.9)))
        XCTAssertTrue(LiveSilencePolicy.isOver(lastPacket: t, now: t.addingTimeInterval(10)))
    }

    // MARK: 0D record mode

    func testToggleSendsStreamModeAfterUnlockAndLocalWhenSwitchedOff() {
        XCTAssertEqual(RecordModeFrame.action(enabled: true, streamModeSet: false, recording: false, available: true), .setStream, "after unlock, toggle on: 0D 11")
        XCTAssertEqual(RecordModeFrame.action(enabled: false, streamModeSet: false, recording: false, available: true), .none, "a fresh connection is already local")
        XCTAssertEqual(RecordModeFrame.action(enabled: false, streamModeSet: true, recording: false, available: true), .setLocal, "switched off while connected: 0D 01")
        XCTAssertEqual(RecordModeFrame.action(enabled: true, streamModeSet: true, recording: false, available: true), .none)
        XCTAssertEqual(RecordModeFrame.action(enabled: true, streamModeSet: false, recording: true, available: true), .deferred, "only while idle")
        XCTAssertEqual(RecordModeFrame.action(enabled: false, streamModeSet: true, recording: true, available: true), .deferred)
        XCTAssertEqual(RecordModeFrame.frame(stream: true), [0x0D, 0x11])
        XCTAssertEqual(RecordModeFrame.frame(stream: false), [0x0D, 0x01])
        XCTAssertTrue(RecordModeFrame.confirmed(reply: [0x11, 0x01], stream: true))
        XCTAssertFalse(RecordModeFrame.confirmed(reply: [0x11, 0x00], stream: true))
        XCTAssertFalse(RecordModeFrame.confirmed(reply: [0x01, 0x01], stream: true))
        XCTAssertFalse(RecordModeFrame.confirmed(reply: nil, stream: false))
    }

    func testRecordModeAllowlistAcceptsOnlyTheTwoModes() {
        for scope in [CommandScope.read, .recording, .cleanup, .firmware] {
            XCTAssertNoThrow(try CardProtocol.validate([0x0D, 0x11], scope: scope))
            XCTAssertNoThrow(try CardProtocol.validate([0x0D, 0x01], scope: scope))
            for bad in [[0x0D], [0x0D, 0x00], [0x0D, 0x02], [0x0D, 0x10], [0x0D, 0xFF], [0x0D, 0x11, 0x00]] as [[UInt8]] {
                XCTAssertThrowsError(try CardProtocol.validate(bad, scope: scope), CardProtocol.hex(bad))
            }
        }
    }

    // MARK: streamed recordings

    func testRecordMode10CanNeverBeSentAndRealtimeIsMode11() {
        XCTAssertTrue(LiveAudio.available)
        XCTAssertEqual(LiveAudio.modeStream, 0x11)
        XCTAssertNotEqual(LiveAudio.modeStream, LiveAudio.forbiddenMode)
        for scope in [CommandScope.read, .recording, .cleanup, .firmware] {
            XCTAssertThrowsError(try CardProtocol.validate([0x0D, 0x10], scope: scope), "0D 10 hangs the firmware")
        }
        XCTAssertNotEqual(RecordModeFrame.frame(stream: true), [0x0D, 0x10])
        XCTAssertNotEqual(RecordModeFrame.frame(stream: false), [0x0D, 0x10])
        XCTAssertEqual(Copy.Live.footer, "The device keeps the full recording.")
    }

    func testToggleDrivesMode11AfterUnlockAndBackToLocalWhenTheCardReports11() {
        XCTAssertEqual(RecordModeFrame.action(enabled: true, streamModeSet: false, recording: false), .setStream, "ON after unlock: 0D 11")
        XCTAssertEqual(RecordModeFrame.action(enabled: false, streamModeSet: true, recording: false), .setLocal, "OFF and 0E says 11: 0D 01")
        XCTAssertEqual(RecordModeFrame.action(enabled: false, streamModeSet: false, recording: false), .none)
        XCTAssertEqual(RecordModeFrame.action(enabled: true, streamModeSet: false, recording: true), .deferred, "idle only")
        // 0E: mode 10 is reset, mode 11 is left to the toggle (no reset while live audio is off any more)
        XCTAssertTrue(RecordModeRecovery.needsReset(mode: 0x10))
        XCTAssertFalse(RecordModeRecovery.needsReset(mode: 0x11))
        XCTAssertFalse(RecordModeRecovery.needsReset(mode: 0x01))
        XCTAssertEqual(RecordModeRecovery.parse(reply: [0x01, 0x01]), 0x01, "observed `0e 01 01` for local")
        XCTAssertEqual(RecordModeRecovery.parse(reply: [0x11, 0x01]), 0x11)
        XCTAssertTrue(RecordModeFrame.confirmed(reply: [0x11, 0x01], stream: true), "0d 11 01")
    }

    func testTheCardFileNameIsSentAsMetaAndTheStartMessageCanCarryIt() {
        XCTAssertEqual(LiveMessages.cardFilename("20261203_133433.asr"), "20261203_133433.asr")
        XCTAssertEqual(LiveMessages.cardFilename("/mnt/sd/20261203_133433.asr"), "20261203_133433.asr", "a path is reduced to the name")
        XCTAssertNil(LiveMessages.cardFilename("20261203_133433"))
        XCTAssertNil(LiveMessages.cardFilename("../x.asr"))
        XCTAssertNil(LiveMessages.cardFilename(nil))
        let meta = (try? JSONSerialization.jsonObject(with: Data(LiveMessages.meta(call: nil, cardFilename: "20261203_133433.asr").utf8))) as? [String: Any]
        XCTAssertEqual(meta?["type"] as? String, "meta")
        XCTAssertEqual(meta?["card_filename"] as? String, "20261203_133433.asr")
        let start = (try? JSONSerialization.jsonObject(with: Data(LiveMessages.start(sessionID: "a", serial: "S", startedAt: Date(), call: nil,
                                                                                     cardFilename: "20261203_133433.asr").utf8))) as? [String: Any]
        XCTAssertEqual(start?["card_filename"] as? String, "20261203_133433.asr")
        XCTAssertEqual(start?["recording_name"] is String, true, "the phone-local label stays")
    }

    func testTheNormalRecordingFlowIsUnchangedByLiveAudio() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let candidates = [here.appendingPathComponent("../../Sources/OpenCardMic"), here.appendingPathComponent("../../../app/Sources/OpenCardMic")]
        guard let dir = candidates.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("CardSession.swift").path) }) else { throw XCTSkip("source not found") }
        let features = try String(contentsOf: dir.appendingPathComponent("SyncController+Features.swift"), encoding: .utf8)
        XCTAssertFalse(features.contains("streamingNow"), "no stream-only branch left")
        XCTAssertFalse(features.contains("LiveStopPlan"))
        XCTAssertTrue(features.contains("MissedCallPolicy.shouldDelete(finished?.call, filename: finished?.filename)"), "missed-call deletion as before")
        XCTAssertTrue(features.contains("syncAfter = true"), "the card file is downloaded as usual")
    }

    // MARK: -live names in the list

    func testLiveNamesParseAndAreMarked() {
        let base = RecordingName.date(from: "20261202_103000.asr")
        XCTAssertNotNil(base)
        for n in ["20261202_103000-live.asr", "20261202_103000-live2.asr", "20261202_103000-live3.asr", "20261202_103000-live999.asr"] {
            XCTAssertEqual(RecordingName.date(from: n), base, n)
            XCTAssertTrue(RecordingName.isLive(n), n)
        }
        XCTAssertFalse(RecordingName.isLive("20261202_103000.asr"))
        XCTAssertNil(RecordingName.date(from: "20261202_103000-live1234.asr"))
        XCTAssertNil(RecordingName.date(from: "20261202_103000-other.asr"))
        XCTAssertEqual(InlinePlaybackRules.cacheFileName(for: "20261202_103000-live.asr"), "20261202_103000-live.caf")
    }

    func testServerListParsesSourceAndLiveAndOlderServersOmitThem() throws {
        let body = #"""
        {"items":[
          {"id":"5d0f2d6e-1111-4222-8333-444455556666","name":"20261202_103000-live.asr","size":1043200,"duration_sec":640.6,
           "audio_ready":true,"source":"live","live":{"session_id":"x","gaps":1,"gap_ms":600,"interrupted":false}},
          {"id":"5d0f2d6e-1111-4222-8333-444455557777","name":"20261201_101500.asr","size":240000,"duration_sec":60,"audio_ready":true}
        ],"next_cursor":null,"has_more":false}
        """#
        guard case .page(let items, _, _) = ServerListParser.parse(status: 200, body: Data(body.utf8)) else { return XCTFail("parse") }
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].source, "live")
        XCTAssertEqual(items[0].live, ServerLiveInfo(gaps: 1, gapMs: 600, interrupted: false))
        XCTAssertTrue(items[0].isLive)
        XCTAssertNil(items[1].source, "older servers omit it: a card recording")
        XCTAssertFalse(items[1].isLive)
        // an old cached item without the new fields still decodes
        let old = #"{"id":"5d0f2d6e-1111-4222-8333-444455557777","name":"20261201_101500.asr","size":1,"durationS":2,"audioReady":true}"#
        let decoded = try JSONDecoder().decode(ServerRecording.self, from: Data(old.utf8))
        XCTAssertNil(decoded.source)
    }
}

final class WakeWindowTests: XCTestCase {
    private let t = Date(timeIntervalSince1970: 1_800_000_000)

    func testWakeWindowCountsTicksAndSummarisesAtTheNextWake() {
        var tr = WakeTracker()
        XCTAssertNil(tr.wake(at: t, source: "B5", state: "background", remaining: 9.5, extended: false))
        for i in 1...4 { tr.tick(at: t.addingTimeInterval(Double(i)), remaining: 9.5 - Double(i)) }
        tr.callEvent()
        XCTAssertNil(tr.wake(at: t.addingTimeInterval(4.5), source: "B5", state: "background", remaining: 5, extended: false),
                     "a wake inside an open window only counts")
        let summary = tr.wake(at: t.addingTimeInterval(30), source: "ble", state: "background", remaining: 9.8, extended: false)
        XCTAssertNotNil(summary)
        XCTAssertTrue(summary!.contains("via B5 (background)"), summary!)
        XCTAssertTrue(summary!.contains("awake 4.0 s"), summary!)
        XCTAssertTrue(summary!.contains("ticks 4"), summary!)
        XCTAssertTrue(summary!.contains("wakes 2"), summary!)
        XCTAssertTrue(summary!.contains("remaining 9.5s -> 5.5s"), summary!)
        XCTAssertTrue(summary!.contains("call events 1"), summary!)
        XCTAssertEqual(tr.window?.ticks, 0, "a new window started")
    }

    func testExtendedAndUnlimitedRemainingAreShown() {
        var tr = WakeTracker()
        _ = tr.wake(at: t, source: "B5", state: "background", remaining: .greatestFiniteMagnitude, extended: true)
        let line = tr.closeWindow()!
        XCTAssertTrue(line.contains("unlimited"), line)
        XCTAssertTrue(line.contains("extended"), line)
        XCTAssertNil(tr.closeWindow())
    }

    func testAWindowIsOverAfterTheTicksStop() {
        var w = WakeWindow(startedAt: t, source: "B5", state: "background", remaining: 10, extended: false)
        w.tick(at: t.addingTimeInterval(1), remaining: 9)
        XCTAssertFalse(w.isOver(at: t.addingTimeInterval(4)))
        XCTAssertTrue(w.isOver(at: t.addingTimeInterval(5)))
    }
}

final class DeviceRestartTests: XCTestCase {
    private let v24 = FirmwareVersion(major: 99, minor: 29, patch: 26)

    // MARK: frame and allowlist

    func testRestartFrameIsExactlyAF5242AndOnlyInTheFirmwareScope() {
        XCTAssertEqual(DeviceRestart.frame, [0xAF, 0x52, 0x42])
        XCTAssertNoThrow(try CardProtocol.validate([0xAF, 0x52, 0x42], scope: .firmware))
        for bad in [[0xAF], [0xAF, 0x52], [0xAF, 0x42, 0x52], [0xAF, 0x52, 0x42, 0x00], [0xAF, 0x00, 0x00], [0xAF, 0x52, 0x43]] as [[UInt8]] {
            XCTAssertThrowsError(try CardProtocol.validate(bad, scope: .firmware), CardProtocol.hex(bad))
        }
        for scope in [CommandScope.read, .recording, .cleanup, .lock] {
            XCTAssertThrowsError(try CardProtocol.validate([0xAF, 0x52, 0x42], scope: scope), "never from an ordinary scope")
        }
        XCTAssertTrue(DeviceRestart.confirmed(reply: [0x01]))
        XCTAssertFalse(DeviceRestart.confirmed(reply: [0x00]), "af 00 is a refusal")
        XCTAssertFalse(DeviceRestart.confirmed(reply: nil))
        XCTAssertTrue(DeviceRestart.prefersWithoutResponse(0xAF), "the card resets before the ATT write response")
        XCTAssertFalse(DeviceRestart.prefersWithoutResponse(0xE6))
    }

    func testRecordModeQueryAllowlistAndParsing() {
        for scope in [CommandScope.read, .recording, .firmware] {
            XCTAssertNoThrow(try CardProtocol.validate([0x0E], scope: scope))
            XCTAssertThrowsError(try CardProtocol.validate([0x0E, 0x01], scope: scope))
        }
        XCTAssertEqual(RecordModeRecovery.parse(reply: [0x10]), 0x10)
        XCTAssertNil(RecordModeRecovery.parse(reply: nil))
        XCTAssertNil(RecordModeRecovery.parse(reply: []))
    }

    // MARK: gating by version

    func testRestartIsOfferedOnlyOnLockCapableFirmware99_29_26OrNewer() {
        XCTAssertTrue(DeviceRestart.supported(knowledge: .lockCapable, version: v24))
        XCTAssertTrue(DeviceRestart.supported(knowledge: .lockCapable, version: FirmwareVersion(major: 99, minor: 30, patch: 0)))
        XCTAssertFalse(DeviceRestart.supported(knowledge: .lockCapable, version: FirmwareVersion(major: 99, minor: 29, patch: 25)), "no AF on older firmware (s9g/s9h never shipped)")
        XCTAssertFalse(DeviceRestart.supported(knowledge: .lockCapable, version: nil), "unknown version counts as too old")
        XCTAssertFalse(DeviceRestart.supported(knowledge: .stock, version: v24))
        XCTAssertEqual(StuckAdvice.advice(knowledge: .lockCapable, version: v24), .restartButton)
        XCTAssertEqual(StuckAdvice.advice(knowledge: .lockCapable, version: FirmwareVersion(major: 99, minor: 29, patch: 24)), .holdTheButton)
        XCTAssertEqual(Copy.Restart.holdButton, "Restart it by holding its button for 10 seconds.")
        XCTAssertEqual(Copy.Restart.stuckTitle, "Your device isn't responding")
    }

    // MARK: stuck detection

    func testStuckNeedsA3WithoutE1AndWithoutStatus() {
        XCTAssertTrue(StuckDetector.isStuck(a3Answered: true, batteryAnswered: false, statusAnswered: false, locked: false))
        XCTAssertTrue(StuckDetector.isStuck(a3Answered: true, batteryAnswered: false, statusAnswered: false, locked: true), "a locked card drops 24 anyway; E1 is allowed")
        XCTAssertFalse(StuckDetector.isStuck(a3Answered: true, batteryAnswered: false, statusAnswered: true, locked: false), "24 answers: a link problem")
        XCTAssertFalse(StuckDetector.isStuck(a3Answered: true, batteryAnswered: true, statusAnswered: false, locked: false), "E1 answers")
        XCTAssertFalse(StuckDetector.isStuck(a3Answered: false, batteryAnswered: false, statusAnswered: false, locked: false), "nothing answers: not 'stuck'")
        XCTAssertTrue(StuckRetry.shouldRetry(elapsed: 5))
        XCTAssertFalse(StuckRetry.shouldRetry(elapsed: 20), "then the prompt shows")
        XCTAssertTrue(LinkRetry.shouldRetry(error: DeviceStuck(), elapsed: 5))
        XCTAssertFalse(LinkRetry.shouldRetry(error: DeviceStuck(), elapsed: 25))
    }

    // MARK: restart sequence

    private final class Script {
        var events: [String] = []
        var states: [RecordState?]
        var signal: DeviceRestarter.Signal
        init(states: [RecordState?], signal: DeviceRestarter.Signal) { self.states = states; self.signal = signal }
        func restarter() -> DeviceRestarter {
            return DeviceRestarter(
                recordState: { [self] in
                    events.append("state")
                    return states.isEmpty ? nil : states.removeFirst()
                },
                stopRecording: { [self] in events.append("02 00") },
                sendRestart: { [self] in events.append("AF"); return signal },
                sleep: { [self] in events.append("wait \($0)") })
        }
    }

    func testAnIdleCardIsRestartedAtOnceAndAReplyOrALinkDropIsSuccess() async {
        let idle = Script(states: [.idle], signal: .reply([0x01]))
        let r1 = await idle.restarter().run()
        XCTAssertEqual(r1, .restarted)
        XCTAssertEqual(idle.events, ["state", "AF"])
        let dropped = Script(states: [.idle], signal: .linkDropped)
        let r2 = await dropped.restarter().run()
        XCTAssertEqual(r2, .restarted, "a link drop within 2 s is success, never an error")
        let silent = Script(states: [.idle], signal: .nothing)
        let r3 = await silent.restarter().run()
        XCTAssertEqual(r3, .notConfirmed)
        let refused = Script(states: [.idle], signal: .reply([0x02]))
        let r4 = await refused.restarter().run()
        XCTAssertEqual(r4, .notConfirmed)
        XCTAssertEqual(DeviceRestart.successWindow, 2)
    }

    func testARunningRecordingIsStoppedFirstAndWaitedForUpTo3Seconds() async {
        let s = Script(states: [.recording, .recording, .idle], signal: .linkDropped)
        let r = await s.restarter().run()
        XCTAssertEqual(r, .restarted)
        XCTAssertEqual(s.events, ["state", "02 00", "wait 0.5", "state", "wait 0.5", "state", "AF"], "02 00 before AF, AF after state 00")
        let stuck = Script(states: [.recording], signal: .linkDropped)   // later reads get no answer
        let r2 = await stuck.restarter().run()
        XCTAssertEqual(r2, .restarted, "a card that stops answering is restarted anyway")
        XCTAssertEqual(stuck.events.filter { $0 == "02 00" }.count, 1)
        XCTAssertEqual(stuck.events.filter { $0.hasPrefix("wait") }.count, 6, "gives up after 3 s")
        XCTAssertEqual(stuck.events.last, "AF")
        let paused = Script(states: [.paused, .idle], signal: .reply([1]))
        _ = await paused.restarter().run()
        XCTAssertTrue(paused.events.contains("02 00"))
        let silentCard = Script(states: [], signal: .reply([1]))
        _ = await silentCard.restarter().run()
        XCTAssertEqual(silentCard.events, ["state", "AF"], "no answer at all: nothing to stop first")
    }

    func testRefusedBecauseAnUpdateIsOpenIsReportedNotRetried() async {
        let open = Script(states: [.idle], signal: .reply([0x00]))
        let r = await open.restarter().run()
        XCTAssertEqual(r, .updateOpen)
        XCTAssertEqual(open.events, ["state", "AF"], "sent once, no retry loop")
        XCTAssertTrue(DeviceRestart.refusedUpdateOpen(reply: [0x00]))
        XCTAssertFalse(DeviceRestart.refusedUpdateOpen(reply: [0x01]))
        XCTAssertFalse(DeviceRestart.refusedUpdateOpen(reply: nil))
        XCTAssertEqual(Copy.Restart.updateOpen, "A firmware update is still open on the device. Hold its button for 10 seconds.")
        let dropped = Script(states: [.idle], signal: .linkDropped)
        let ok = await dropped.restarter().run()
        XCTAssertEqual(ok, .restarted, "a link drop is still success")
    }

    func testNoRestartWithinAMinuteOfE6AndTheTimeIsPersistedPerSerial() {
        let e6 = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(RestartGuard.blocked(lastE6: e6, now: e6.addingTimeInterval(1)))
        XCTAssertTrue(RestartGuard.blocked(lastE6: e6, now: e6.addingTimeInterval(59)))
        XCTAssertFalse(RestartGuard.blocked(lastE6: e6, now: e6.addingTimeInterval(60)))
        XCTAssertFalse(RestartGuard.blocked(lastE6: nil, now: e6), "never installed: not blocked")
        XCTAssertFalse(RestartGuard.blocked(lastE6: e6, now: e6.addingTimeInterval(-3600)), "a clock set back is not 'recent'")
        let stored = RestartGuard.encode(["A": e6, "B": e6.addingTimeInterval(5)])
        let back = RestartGuard.decode(stored)
        XCTAssertEqual(back["A"], e6)
        XCTAssertEqual(back["B"], e6.addingTimeInterval(5))
        XCTAssertNil(back["C"], "another device is unaffected")
        XCTAssertTrue(RestartGuard.decode(nil).isEmpty)
    }

    func testReconnectBudgetKeepsTheNinetySeconds() {
        XCTAssertEqual(DeviceRestart.reconnectBudget, 90)
    }

    // MARK: 0E record mode recovery

    func testAStreamModeCardIsPutBackToLocal() {
        XCTAssertTrue(RecordModeRecovery.needsReset(mode: 0x10), "mode 10 leaves no files: back to 0D 01")
        XCTAssertFalse(RecordModeRecovery.needsReset(mode: 0x01))
        XCTAssertFalse(RecordModeRecovery.needsReset(mode: nil), "no answer: nothing is sent")
        XCTAssertFalse(RecordModeRecovery.needsReset(mode: 0x11), "realtime is the toggle's business")
        XCTAssertNoThrow(try CardProtocol.validate(RecordModeFrame.frame(stream: false), scope: .read), "0D 01 is on the allowlist")
    }
}

final class ChargeIndicatorTests: XCTestCase {
    private let t = Date(timeIntervalSince1970: 1_800_000_000)

    func testChargingAndUsbTextsFromTheLast24Read() {
        let c = ChargeIndicator.make(charging: true, usb: false, at: t, now: t.addingTimeInterval(60))
        XCTAssertEqual(c?.text, "Charging")
        XCTAssertEqual(c?.symbol, "battery.100.bolt")
        let both = ChargeIndicator.make(charging: true, usb: true, at: t, now: t)
        XCTAssertEqual(both?.text, "Charging · On USB")
        let usb = ChargeIndicator.make(charging: false, usb: true, at: t, now: t)
        XCTAssertEqual(usb?.text, "On USB")
        XCTAssertEqual(usb?.symbol, "battery.100")
        XCTAssertNil(ChargeIndicator.make(charging: false, usb: false, at: t, now: t), "nothing to show")
        XCTAssertNil(ChargeIndicator.make(charging: nil, usb: nil, at: t, now: t))
    }

    func testAnOldReadingIsNotShown() {
        XCTAssertNotNil(ChargeIndicator.make(charging: true, usb: false, at: t, now: t.addingTimeInterval(899)))
        XCTAssertNil(ChargeIndicator.make(charging: true, usb: false, at: t, now: t.addingTimeInterval(900)), "a heartbeat can't refresh it: 15 min rule")
        XCTAssertNil(ChargeIndicator.make(charging: true, usb: false, at: nil, now: t), "no read yet")
    }

    func testEach24ReadRefreshesTheRecord() {
        var meta: CardMeta? = nil
        let charging = CardProtocol.parseDeviceInfo([0, 1, 0, 80, 1, 2, 4] + Array("v99.29.26".utf8))!
        meta = DeviceMetaIngest.merged(meta, info: charging, storage: nil, now: t)
        XCTAssertEqual(meta?.charging, true)
        XCTAssertEqual(meta?.usb, true)
        XCTAssertEqual(meta?.batteryAt, t)
        let off = CardProtocol.parseDeviceInfo([0, 0, 0, 79, 0, 2, 4] + Array("v99.29.26".utf8))!
        meta = DeviceMetaIngest.merged(meta, info: off, storage: nil, now: t.addingTimeInterval(300))
        XCTAssertEqual(meta?.charging, false)
        XCTAssertEqual(meta?.usb, false)
        XCTAssertNil(ChargeIndicator.make(charging: meta?.charging, usb: meta?.usb, at: meta?.batteryAt, now: t.addingTimeInterval(301)))
    }
}

final class HeartbeatDeclinedTests: XCTestCase {
    private let v = FirmwareVersion(major: 99, minor: 29, patch: 26)
    private let caps = DeviceCaps.parse([1, 0x1F, 4, 0x96])

    private func run(reply: [UInt8]?, wanted: UInt8 = 5) async -> (HeartbeatConfigurator.Outcome, Int) {
        final class Counter { var n = 0 }
        let c = Counter()
        let cfg = HeartbeatConfigurator(exchange: { _, _ in c.n += 1; return reply })
        let o = await cfg.apply(knowledge: .lockCapable, caps: caps, version: v, wanted: wanted)
        return (o, c.n)
    }

    func testB4ZeroZeroToANonZeroRequestIsUnavailableAndNotRetried() async {
        let r = await run(reply: [0x00, 0x00])
        XCTAssertEqual(r.0, .unavailable)
        XCTAssertEqual(r.1, 1, "no retry")
    }

    func testOtherRepliesStayNotConfirmed() async {
        let oldSecs = await run(reply: [0x07, 0x00])       // invalid interval: [B4, oldsecs, 00]
        XCTAssertEqual(oldSecs.0, .notConfirmed)
        let silent = await run(reply: nil)
        XCTAssertEqual(silent.0, .notConfirmed)
        XCTAssertEqual(silent.1, 2, "silence is asked once more, as before")
        let short = await run(reply: [0x00])
        XCTAssertEqual(short.0, .notConfirmed)
        let ok = await run(reply: [0x05, 0x01])
        XCTAssertEqual(ok.0, .confirmed(5), "the next successful reply clears the notice")
    }

    func testOffRequestsNeverCountAsUnavailable() async {
        XCTAssertFalse(HeartbeatProtocol.unavailable(reply: [0x00, 0x00], requested: 0))
        XCTAssertTrue(HeartbeatProtocol.unavailable(reply: [0x00, 0x00], requested: 3))
        XCTAssertFalse(HeartbeatProtocol.unavailable(reply: [0x00, 0x00, 0x01], requested: 3))
        XCTAssertFalse(HeartbeatProtocol.unavailable(reply: nil, requested: 3))
    }

    func testTheNoticeShowsOnlyWhileDeclinedAndTheHeartbeatIsChosen() {
        XCTAssertTrue(HeartbeatNotice.visible(declined: true, method: .deviceHeartbeat, recordCalls: true))
        XCTAssertFalse(HeartbeatNotice.visible(declined: false, method: .deviceHeartbeat, recordCalls: true), "cleared by the next b4 <secs> 01")
        XCTAssertFalse(HeartbeatNotice.visible(declined: true, method: .backgroundAudio, recordCalls: true), "no fallback, and no notice for another method")
        XCTAssertFalse(HeartbeatNotice.visible(declined: true, method: .deviceHeartbeat, recordCalls: false))
        XCTAssertEqual(Copy.Detection.heartbeatDeclined, "Calls won't be detected until the device reconnects.")
    }
}

final class CapsBit5Tests: XCTestCase {
    func testCaps0x3fIsToleratedAndChangesNothing() async {
        let caps = DeviceCaps.parse([1, 0x3F, 4, 0x96])
        XCTAssertEqual(caps?.bits, 0x3F)
        XCTAssertEqual(caps?.haptics, true); XCTAssertEqual(caps?.heartbeat, true); XCTAssertEqual(caps?.localClock, true)
        XCTAssertEqual(caps?.diagnostic, true)
        XCTAssertEqual(DeviceCaps.parse([1, 0x1F, 4, 0x96])?.diagnostic, false)
        let v = FirmwareVersion(major: 99, minor: 29, patch: 28)
        XCTAssertTrue(HeartbeatPolicy.supported(knowledge: .lockCapable, capabilityBits: 0x3F, version: v), "bit 5 must not break the heartbeat gate")
        XCTAssertTrue(HeartbeatPolicy.isOffered(knowledge: .lockCapable, capabilityBits: 0x3F, version: v))
        XCTAssertFalse(HeartbeatPolicy.supported(knowledge: .lockCapable, capabilityBits: 0x20, version: v), "bit 5 alone is not the heartbeat")
        final class Dev { var sent: [[UInt8]] = [] }
        let d = Dev()
        let cfg = HeartbeatConfigurator(exchange: { f, _ in d.sent.append(f); return [f[1], 1] })
        let o = await cfg.apply(knowledge: .lockCapable, caps: caps, version: v, wanted: 5)
        XCTAssertEqual(o, .confirmed(5))
        XCTAssertEqual(d.sent, [[0xB4, 5]])
    }
}

final class WakeLogTests: XCTestCase {
    private let t = Date(timeIntervalSince1970: 1_800_000_000)

    func testBeatsAreLoggedEveryTimeInTheBackgroundAndOncePerMinuteWhenActive() {
        XCTAssertTrue(BeatLogPolicy.shouldLog(active: false, last: t, now: t.addingTimeInterval(1)), "background: never rate limited")
        XCTAssertTrue(BeatLogPolicy.shouldLog(active: true, last: nil, now: t))
        XCTAssertFalse(BeatLogPolicy.shouldLog(active: true, last: t, now: t.addingTimeInterval(59)))
        XCTAssertTrue(BeatLogPolicy.shouldLog(active: true, last: t, now: t.addingTimeInterval(60)))
        XCTAssertTrue(BeatLogPolicy.shouldLog(active: true, last: t, now: t.addingTimeInterval(-10)), "a clock set back does not mute it")
    }

    func testTheRejectionLineIsThrottled() {
        var th = LogThrottle(interval: 30)
        XCTAssertTrue(th.allow(at: t))
        XCTAssertFalse(th.allow(at: t.addingTimeInterval(6)))
        XCTAssertFalse(th.allow(at: t.addingTimeInterval(29)))
        XCTAssertTrue(th.allow(at: t.addingTimeInterval(30)))
    }

    func testTheSinceBackgroundSummaryCountsWhatArrived() {
        var c = BackgroundBeatCounter()
        XCTAssertNil(c.foreground(at: t, linkOpen: true), "never backgrounded: no line")
        c.notification()
        c.enteredBackground(at: t)
        c.notification(); c.notification()
        XCTAssertNil(c.beat(seq: 4, at: t.addingTimeInterval(6)), "first beat has no previous one")
        c.notification()
        XCTAssertEqual(c.beat(seq: 5, at: t.addingTimeInterval(12.5))!, 6.5, accuracy: 0.001)
        c.notification()
        let line = c.foreground(at: t.addingTimeInterval(125), linkOpen: true)
        XCTAssertEqual(line, "Since background (125 s): 4 notification(s), 2 heartbeat(s), last seq 5, link open: yes")
        XCTAssertNil(c.foreground(at: t.addingTimeInterval(130), linkOpen: true), "reported once")
        c.enteredBackground(at: t.addingTimeInterval(200))
        XCTAssertEqual(c.foreground(at: t.addingTimeInterval(230), linkOpen: false),
                       "Since background (30 s): 0 notification(s), 0 heartbeat(s), last seq none, link open: no")
    }

    func testLineFormats() {
        XCTAssertEqual(WakeLines.beat(seq: 7, state: "background", remaining: 9.84, calls: 1), "B5 #7 state=background remaining=9.8s calls=1")
        XCTAssertEqual(WakeLines.beat(seq: 7, state: "active", remaining: .greatestFiniteMagnitude, calls: 0), "B5 #7 state=active remaining=unlimited calls=0")
        XCTAssertEqual(WakeLines.heartbeatWake(elapsed: 6.02, seq: 8), "Heartbeat wake #8: 6.0 s since the previous B5")
        XCTAssertEqual(WakeLines.heartbeatWake(elapsed: nil, seq: 0), "Heartbeat wake #0: first beat since the previous B5")
        XCTAssertEqual(WakeLines.callSnapshot([], state: "background"), "Observer calls (background): none")
        XCTAssertEqual(WakeLines.callSnapshot([WakeLines.call(id: "ABCDEF12-0000", outgoing: false, connected: true, ended: false)], state: "background"),
                       "Observer calls (background): ABCDEF12 in connected=true ended=false")
        XCTAssertEqual(WakeLines.disconnect(state: "background", error: nil, current: true), "Disconnect callback: state=background current=yes error=none")
        XCTAssertEqual(WakeLines.disconnect(state: "active", error: "timeout", current: false), "Disconnect callback: state=active current=no error=timeout")
        XCTAssertEqual(WakeLines.rejected(uuid: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E", state: "background"),
                       "Notification ignored (not the current peripheral): characteristic 6E400002-B5A3-F393-E0A9-E50E24DCCA9E, state=background")
        XCTAssertEqual(WakeLines.scene(from: "active", to: "background"), "Scene phase: active -> background")
    }
}

final class SheetDetentTests: XCTestCase {
    func testTheMeasuredHeightWinsOnceItIsKnown() {
        XCTAssertEqual(SheetDetentRule.height(measured: 0, fallback: 420), 420, "not laid out yet: the fallback")
        XCTAssertEqual(SheetDetentRule.height(measured: 40, fallback: 420), 420, "a tiny first measurement is ignored")
        XCTAssertEqual(SheetDetentRule.height(measured: 512, fallback: 420), 512, "taller than the fallback: the sheet grows, nothing is cut")
        XCTAssertEqual(SheetDetentRule.height(measured: 350, fallback: 420), 350, "shorter content: the sheet shrinks to it")
    }

    func testTheFallbackIsOnlyUsedBeforeTheFirstMeasurement() {
        XCTAssertEqual(SheetDetentRule.fallback, 360)
        XCTAssertEqual(SheetDetentRule.height(measured: 0, fallback: SheetDetentRule.fallback), 360)
    }
}

final class NativeCopyTests: XCTestCase {
    func testShortenedCopyFollowsTheApprovedTable() {
        XCTAssertEqual(Copy.Live.footer, "The device keeps the full recording.")
        XCTAssertEqual(Copy.Detection.heartbeatDeclined, "Calls won't be detected until the device reconnects.")
        XCTAssertEqual(Copy.Detection.audioFooter, "Most reliable; uses the most battery.")
        XCTAssertEqual(Copy.Detection.heartbeatFooter, "Uses less battery but may start recording a few seconds late.")
        XCTAssertEqual(Copy.Restart.confirmMessage, "A recording in progress may be lost.")
        XCTAssertEqual(Copy.Calls.settingsFooter, "Uses significantly more iPhone battery.")
        XCTAssertEqual(Copy.Limited.footer, "Recordings stay on the device.")
        XCTAssertEqual(HomeLogic.autoPausedDetail, "Automatic sync is paused until you turn it on in Settings.")
        XCTAssertEqual(HomeLogic.releasedLine, "Other apps can use the device until you reconnect.")
    }
}


final class BackgroundReconnectTests: XCTestCase {
    func testABackgroundConnectHasNoTimeoutAndNeverScans() {
        XCTAssertEqual(BackgroundLinkPolicy.connectTimeout(background: false), 60, "foreground keeps its timeout")
        XCTAssertGreaterThanOrEqual(BackgroundLinkPolicy.connectTimeout(background: true), 7 * 24 * 3600)
        XCTAssertTrue(BackgroundLinkPolicy.allowScan(wanted: true, background: false))
        XCTAssertFalse(BackgroundLinkPolicy.allowScan(wanted: true, background: true), "no scan in the background")
        XCTAssertFalse(BackgroundLinkPolicy.allowScan(wanted: false, background: false))
    }

    func testRestorationPicksTheStoredDeviceOnly() {
        let a = UUID(), b = UUID()
        XCTAssertEqual(RestorePolicy.choose(restored: [a, b], stored: b), b)
        XCTAssertNil(RestorePolicy.choose(restored: [a], stored: b))
        XCTAssertNil(RestorePolicy.choose(restored: [a], stored: nil))
        XCTAssertNil(RestorePolicy.choose(restored: [], stored: a))
    }

    func testLogLinesCarryTheAppState() {
        XCTAssertEqual(NotifyLines.state(uuid: "6E400002", notifying: false, error: nil, appState: "background"),
                       "Notify state 6E400002: isNotifying=no error=none state=background")
        XCTAssertEqual(NotifyLines.restored(id: "ABCDEF12-0000", peripheralState: "2", services: 1, appState: "background"),
                       "Restored peripheral ABCDEF12: 2, 1 service(s), state=background")
        XCTAssertEqual(NotifyLines.pendingConnect(id: "ABCDEF12-0000", background: true, appState: "background"),
                       "Pending connect to ABCDEF12 (no timeout, state=background)")
        XCTAssertEqual(NotifyLines.pendingConnect(id: "ABCDEF12-0000", background: false, appState: "active"),
                       "Connecting to ABCDEF12 (state=active)")
        XCTAssertEqual(NotifyLines.connected(appState: "background", current: true), "Connect callback: state=background current=yes")
    }
}

final class CardDiagTests: XCTestCase {
    private let sample: [UInt8] = [1, 7, 0x02, 0x08, 1, 0, 12, 0, 3, 0, 4, 0, 5, 0, 11, 0x00, 0x10]

    func testParseUsesTheNamedLittleEndianFields() throws {
        let r = try XCTUnwrap(CardDiag.parse(sample))
        XCTAssertTrue(r.armed)
        XCTAssertEqual(r.period, 7)
        XCTAssertFalse(r.poison)
        XCTAssertTrue(r.authConnIsSlot)
        XCTAssertEqual(r.workFlags, 0x08)
        XCTAssertEqual(r.queue, 1)
        XCTAssertEqual(r.runs, 12)
        XCTAssertEqual(r.skipAlive, 3)
        XCTAssertEqual(r.skipBusy, 4)
        XCTAssertEqual(r.skipNf, 5)
        XCTAssertEqual(r.seq, 11)
        XCTAssertEqual(r.aliveMask, 0)
        XCTAssertEqual(r.liveMask, 0x10)
        var big = sample
        big[6] = 0x34; big[7] = 0x12
        XCTAssertEqual(CardDiag.parse(big)?.runs, 0x1234)
        XCTAssertNil(CardDiag.parse(Array(sample.dropLast())), "short reply")
        XCTAssertNil(CardDiag.parse(nil))
    }

    func testTheLineNamesEveryField() throws {
        let line = CardDiag.line(try XCTUnwrap(CardDiag.parse(sample)), reason: "foreground")
        XCTAssertEqual(line, "B7 (foreground): armed=yes period=7 s poison=no slot=yes work=0x08 (delayed) queue=system "
                       + "lastRelease=clean runs=12 skipAlive=3 skipBusy=4 skipNf=5 seq=11 aliveMask=0x00 (alive) liveMask=0x10 (not the vendor slot)")
        XCTAssertEqual(CardDiag.workName(0x03), "running+canceling")
        XCTAssertEqual(CardDiag.releaseName(0xFF), "poisoned")
        XCTAssertEqual(CardDiag.maskName(0x09), "not armed, not authenticated")
    }

    func testB7IsOnlyAllowedWithoutPayloadAndOnlyForLockCapableCapsBit5() {
        XCTAssertNoThrow(try CardProtocol.validate([0xB7]))
        XCTAssertThrowsError(try CardProtocol.validate([0xB7, 0x00]))
        let with = DeviceCaps(version: 1, bits: 0x3F, maxVib: 0, maxLedDur: 0)
        let without = DeviceCaps(version: 1, bits: 0x1F, maxVib: 0, maxLedDur: 0)
        XCTAssertTrue(CardDiag.mayRead(knowledge: .lockCapable, caps: with))
        XCTAssertFalse(CardDiag.mayRead(knowledge: .lockCapable, caps: without), "older firmware")
        XCTAssertFalse(CardDiag.mayRead(knowledge: .lockCapable, caps: nil), "silent B3")
        XCTAssertFalse(CardDiag.mayRead(knowledge: .stock, caps: with), "never a stock card")
        XCTAssertFalse(CardDiag.mayRead(knowledge: .unknown, caps: with))
    }

    func testTheObserverSnapshotIsRateLimitedAndOnlyForHeartbeatsOrCalls() {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(SnapshotLogPolicy.shouldLog(heartbeat: false, callsEmpty: true, last: nil, now: t), "a download notification with no call")
        XCTAssertTrue(SnapshotLogPolicy.shouldLog(heartbeat: true, callsEmpty: true, last: nil, now: t))
        XCTAssertTrue(SnapshotLogPolicy.shouldLog(heartbeat: false, callsEmpty: false, last: nil, now: t), "a call exists")
        XCTAssertFalse(SnapshotLogPolicy.shouldLog(heartbeat: true, callsEmpty: false, last: t, now: t.addingTimeInterval(9)))
        XCTAssertTrue(SnapshotLogPolicy.shouldLog(heartbeat: true, callsEmpty: false, last: t, now: t.addingTimeInterval(10)))
        var n = 0
        var last: Date?
        for i in 0..<100 {   // a hundred notifications in one second
            let now = t.addingTimeInterval(Double(i) * 0.01)
            if SnapshotLogPolicy.shouldLog(heartbeat: false, callsEmpty: false, last: last, now: now) { n += 1; last = now }
        }
        XCTAssertEqual(n, 1)
    }
}

final class LogShippingTests: XCTestCase {
    private func entries(_ texts: [String], from start: Int = 1) -> [LogEntry] {
        return texts.enumerated().map { LogEntry(id: start + $0.offset, text: $0.element) }
    }

    func testOnlyNewLinesAreShippedAndTheCursorAdvances() throws {
        let all = entries(["10:00:00 a", "10:00:01 b", "10:00:02 c"])
        let first = try XCTUnwrap(LogShipping.nextBatch(entries: all, after: 0))
        XCTAssertEqual(first.text, "10:00:00 a\n10:00:01 b\n10:00:02 c\n")
        XCTAssertEqual(first.lastID, 3)
        XCTAssertNil(LogShipping.nextBatch(entries: all, after: 3), "nothing new")
        let more = all + entries(["10:00:03 d"], from: 4)
        XCTAssertEqual(LogShipping.nextBatch(entries: more, after: 3)?.text, "10:00:03 d\n")
    }

    func testABatchIsBoundedAndTheRestFollows() throws {
        let line = String(repeating: "x", count: 99)
        let all = entries(Array(repeating: line, count: 10))
        let b = try XCTUnwrap(LogShipping.nextBatch(entries: all, after: 0, maxBytes: 350))
        XCTAssertEqual(b.lines, 3)
        XCTAssertEqual(b.lastID, 3)
        let b2 = try XCTUnwrap(LogShipping.nextBatch(entries: all, after: b.lastID, maxBytes: 350))
        XCTAssertEqual(b2.lastID, 6)
        let huge = entries([String(repeating: "y", count: 1000)])
        XCTAssertEqual(LogShipping.nextBatch(entries: huge, after: 0, maxBytes: 10)?.lines, 1, "one line always goes")
    }

    func testDroppedLinesAreMarkedAndUploadStatusLinesAreNotShippedAlone() throws {
        let tail = entries(["10:00:09 z"], from: 9)
        let b = try XCTUnwrap(LogShipping.nextBatch(entries: tail, after: 3))
        XCTAssertTrue(b.text.hasPrefix("# 5 line(s) were dropped"))
        let only = entries(["10:00:00 Log upload failed: timeout", "10:00:01 Log upload: sent 4 line(s)"])
        XCTAssertNil(LogShipping.nextBatch(entries: only, after: 0), "no feedback loop")
        let mixed = entries(["10:00:00 real line", "10:00:01 Log upload failed: x"])
        XCTAssertEqual(LogShipping.nextBatch(entries: mixed, after: 0)?.lines, 2)
        XCTAssertTrue(LogShipping.isShipperLine("10:00:00 Log upload: sent 1 line(s)"))
        XCTAssertFalse(LogShipping.isShipperLine("10:00:00 Log uploaded something else? no"))
    }

    func testSecretsNeverSurviveShipping() {
        let token = "s3cr3t-TOKEN-value-123"
        let text = ["Authorization: Bearer abc.def.ghi-123456", "GET https://srv.example/v1/x?token=\(token)&a=1",
                    "setup key=ABCD1234EFGH", "stored \(token) plainly", "https://user:pass@host", "Key <key hidden>"].joined(separator: "\n")
        let out = LogShipping.redacted(text, secrets: [token])
        for leak in ["abc.def.ghi-123456", token, "ABCD1234EFGH", "user:pass"] {
            XCTAssertFalse(out.contains(leak), leak)
        }
        XCTAssertTrue(out.contains("a=1"))
        XCTAssertTrue(out.contains("Key <key hidden>"))
    }

    func testAttemptRules() {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(LogShipping.shouldAttempt(enabled: false, configured: true, lastAttempt: nil, lastFailed: false, now: t, force: false), "off by default")
        XCTAssertTrue(LogShipping.shouldAttempt(enabled: false, configured: true, lastAttempt: nil, lastFailed: false, now: t, force: true), "Send now")
        XCTAssertFalse(LogShipping.shouldAttempt(enabled: true, configured: false, lastAttempt: nil, lastFailed: false, now: t, force: true), "no server")
        XCTAssertFalse(LogShipping.shouldAttempt(enabled: true, configured: true, lastAttempt: t, lastFailed: false, now: t.addingTimeInterval(59), force: false))
        XCTAssertTrue(LogShipping.shouldAttempt(enabled: true, configured: true, lastAttempt: t, lastFailed: false, now: t.addingTimeInterval(60), force: false))
        XCTAssertFalse(LogShipping.shouldAttempt(enabled: true, configured: true, lastAttempt: t, lastFailed: true, now: t.addingTimeInterval(119), force: false), "retry later")
        XCTAssertTrue(LogShipping.shouldAttempt(enabled: true, configured: true, lastAttempt: t, lastFailed: true, now: t.addingTimeInterval(120), force: false))
    }

    func testHeaders() {
        let h = LogShipping.headers(install: "ID", appVersion: "1.0 (7)", serials: ["SN1", ""], token: "T")
        XCTAssertEqual(h["Authorization"], "Bearer T")
        XCTAssertEqual(h["Content-Encoding"], "gzip")
        XCTAssertEqual(h["X-OCM-Install"], "ID")
        XCTAssertEqual(h["X-OCM-App-Version"], "1.0 (7)")
        XCTAssertEqual(h["X-OCM-Serials"], "SN1")
        XCTAssertNil(LogShipping.headers(install: "ID", appVersion: "v", serials: [], token: "T")["X-OCM-Serials"])
    }

    func testGzipContainerIsValid() throws {
        XCTAssertEqual(Gzip.crc32(Array("123456789".utf8)), 0xCBF4_3926)
        let text = String(repeating: "log line with some text\n", count: 5000)
        let data = Gzip.compress(text)
        XCTAssertEqual(Array(data.prefix(3)), [0x1F, 0x8B, 0x08])
        let tail = Array(data.suffix(8))
        let crc = UInt32(tail[0]) | UInt32(tail[1]) << 8 | UInt32(tail[2]) << 16 | UInt32(tail[3]) << 24
        let size = UInt32(tail[4]) | UInt32(tail[5]) << 8 | UInt32(tail[6]) << 16 | UInt32(tail[7]) << 24
        XCTAssertEqual(crc, Gzip.crc32(Array(text.utf8)))
        XCTAssertEqual(size, UInt32(text.utf8.count))
        #if os(Linux)
        let gz = URL(fileURLWithPath: "/usr/bin/gzip")
        guard FileManager.default.isExecutableFile(atPath: gz.path) else { throw XCTSkip("no gzip") }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ocm-gz-\(UUID().uuidString).gz")
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let p = Process()
        p.executableURL = gz
        p.arguments = ["-dc", tmp.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        XCTAssertEqual(String(decoding: out, as: UTF8.self), text)
        #endif
    }
}

@MainActor
final class LogShipperSafetyTests: XCTestCase {
    private let cfgA = ServerConfig(url: "https://a.example", token: "token-a-123456", name: "A")
    private let cfgB = ServerConfig(url: "https://b.example", token: "token-b-123456", name: "B")

    private func makeShipper(config: @escaping () -> ServerConfig?, lines: @escaping () -> [LogEntry],
                             sent: @escaping (String, ServerConfig) -> Void,
                             beforeSend: @escaping () -> Void = {}) -> LogShipper {
        let s = LogShipper()
        s.config = config
        s.entries = lines
        s.send = { text, cfg in
            beforeSend()
            sent(text, cfg)
        }
        return s
    }

    func testTheGate() {
        XCTAssertTrue(ShipGate.mayContinue(cancelled: false, force: false, enabled: true, captured: cfgA, current: cfgA))
        XCTAssertFalse(ShipGate.mayContinue(cancelled: true, force: false, enabled: true, captured: cfgA, current: cfgA))
        XCTAssertFalse(ShipGate.mayContinue(cancelled: false, force: false, enabled: false, captured: cfgA, current: cfgA), "opted out")
        XCTAssertTrue(ShipGate.mayContinue(cancelled: false, force: true, enabled: false, captured: cfgA, current: cfgA), "Send now")
        XCTAssertFalse(ShipGate.mayContinue(cancelled: false, force: true, enabled: true, captured: cfgA, current: cfgB), "server replaced")
        XCTAssertFalse(ShipGate.mayContinue(cancelled: false, force: true, enabled: true, captured: cfgA, current: nil), "server removed")
    }

    func testDisablingBetweenBatchesStopsTheSecondBatch() async {
        var entries = (1...3).map { LogEntry(id: $0, text: "10:00:0\($0) " + String(repeating: "x", count: 2000)) }
        var sentTexts: [String] = []
        var shipper: LogShipper!
        shipper = makeShipper(config: { self.cfgA }, lines: { entries }, sent: { t, _ in
            sentTexts.append(t)
            shipper.setEnabled(false)
            entries.append(LogEntry(id: 99, text: "10:00:09 new line after opting out"))
        })
        shipper.setEnabled(true)
        _ = await shipper.ship(force: false)
        XCTAssertEqual(sentTexts.count, 1, "nothing is sent after the opt-out")
        XCTAssertFalse(sentTexts.joined().contains("after opting out"))
        let again = await shipper.ship(force: false)
        XCTAssertEqual(sentTexts.count, 1)
        XCTAssertEqual(again, "Waiting")
        shipper.setEnabled(false)
    }

    func testRemovingOrReplacingTheServerStopsUploadsToTheOldOne() async {
        var current: ServerConfig? = cfgA
        var entries = [LogEntry(id: 1, text: "10:00:01 first")]
        var targets: [String] = []
        var shipper: LogShipper!
        shipper = makeShipper(config: { current }, lines: { entries }, sent: { _, cfg in
            targets.append(cfg.url)
            current = nil
            shipper.serverChanged()
            entries.append(LogEntry(id: 2, text: "10:00:02 second"))
        })
        shipper.setEnabled(true)
        _ = await shipper.sendNow()
        XCTAssertEqual(targets, ["https://a.example"])
        current = cfgB
        _ = await shipper.sendNow()
        XCTAssertEqual(targets, ["https://a.example", "https://b.example"], "the new server gets only what it is configured for")
        shipper.setEnabled(false)
    }

    func testDisablingCancelsTheRunningAutomaticTasks() async {
        let shipper = makeShipper(config: { self.cfgA }, lines: { [] }, sent: { _, _ in })
        shipper.setEnabled(true)
        shipper.requestShip()
        shipper.requestShip()
        XCTAssertGreaterThanOrEqual(shipper.runningTaskCount, 1)
        shipper.setEnabled(false)
        XCTAssertEqual(shipper.runningTaskCount, 0)
        shipper.requestShip()
        XCTAssertEqual(shipper.runningTaskCount, 0, "off means no automatic upload task at all")
    }

    func testSendNowStillWorksWhenSharingIsOff() async {
        var sent = 0
        let shipper = makeShipper(config: { self.cfgA }, lines: { [LogEntry(id: 1, text: "10:00:01 a")] }, sent: { _, _ in sent += 1 })
        let result = await shipper.sendNow()
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(result, "Sent 1 line(s)")
    }
}

final class RedactionGapTests: XCTestCase {
    override func setUp() { LogRedactor.secrets = [] }
    override func tearDown() { LogRedactor.secrets = [] }

    func testAuthorizationValuesAreScrubbedWholeIncludingBasic() {
        for line in ["Authorization: Basic dXNlcjpwYXNzd29yZA==", "authorization=Basic Zm9vOmJhcg==", "Authorization: Bearer abc.def.ghi",
                     "Authorization: Digest username=\"x\", response=\"deadbeefcafe\"", "{\"Authorization\":\"Basic QUJDREVGRw==\"}"] {
            let out = LogRedactor.redact(line)
            for leak in ["dXNlcjpwYXNzd29yZA", "Zm9vOmJhcg", "abc.def.ghi", "deadbeefcafe", "QUJDREVGRw"] {
                XCTAssertFalse(out.contains(leak), "\(leak) in \(out)")
            }
        }
    }

    func testPercentEncodedNamesValuesAndSetupUrisAreCaught() {
        for line in ["GET /x?%74oken=SECRETVALUE123", "setup ocm%3A%2F%2Fhost%3Ftoken%3DSECRETVALUE123%26name%3Dx",
                     "body {\"token\":\"%41BCDEFGH%42SECRET123\"}", "url https://h/?key%3DSECRETVALUE123"] {
            let out = LogRedactor.redact(line)
            XCTAssertFalse(out.contains("SECRETVALUE123") || out.contains("BCDEFGH"), out)
        }
        XCTAssertEqual(LogRedactor.redact("plain 100% sure, 50%25 done"), "plain 100% sure, 50%25 done", "ordinary percent text stays")
    }

    func testKnownSecretIsReplacedBeforeTruncationInEverySpelling() {
        let token = "tok-ABCDEFGH-12345678-xyz"
        LogRedactor.secrets = [token]
        var buffer = LogBuffer(maxEntries: 10, maxLineBytes: 40, maxTotalBytes: 4096)
        let line = String(repeating: "p", count: 20) + " value " + token + " tail"
        let entry = buffer.append(line)
        XCTAssertFalse(entry.text.contains("tok-ABCDEFGH"), "a fragment cut at the line limit must not survive: \(entry.text)")
        XCTAssertFalse(entry.text.contains("tok-A"))
        XCTAssertFalse(LogRedactor.redact("x " + (token.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")).contains("ABCDEFGH"))
        XCTAssertFalse(LogShipping.redacted("some \(token)", secrets: [token]).contains("ABCDEFGH"))
    }
}

final class RedactionScalingTests: XCTestCase {
    override func setUp() { LogRedactor.secrets = ["tok-ABCDEFGH-12345678-xyz"] }
    override func tearDown() { LogRedactor.secrets = [] }

    /// Adversarial lines for every pattern: separator-free repeats, long runs of whitespace, name prefixes, '://' repeats,
    /// percent signs. A megabyte of each must redact in well under a second (no quadratic backtracking).
    private var attacks: [String] {
        let mb = 1_000_000
        func rep(_ s: String) -> String { return String(repeating: s, count: mb / s.count + 1) }
        return [rep("authorization "), rep("Authorization\" "), rep("authorization:"), rep("bearer "), rep("basic "), rep("key "),
                rep("token"), rep("a-key "), rep("://a:"), rep("://"), rep(":@"), rep("%41"), rep("%"), rep("abc_"),
                String(repeating: " ", count: mb), String(repeating: "a", count: mb), "key" + String(repeating: " ", count: mb),
                "authorization" + String(repeating: "\t", count: mb), rep("secret=")]
    }

    func testEveryAttackScalesLinearly() {
        for attack in attacks {
            let start = Date()
            _ = LogRedactor.redact(attack)
            let took = Date().timeIntervalSince(start)
            XCTAssertLessThan(took, 1.5, "\(attack.prefix(20)) took \(took) s")
        }
    }

    func testTheOldQuadraticCaseIsFast() {
        let line = String(repeating: "authorization ", count: 4000)
        let start = Date()
        _ = LogRedactor.redact(line)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2)
    }

    func testAccessTokenAndMixedEncodingOfTheKnownSecret() {
        XCTAssertFalse(LogRedactor.redact("GET /x?access_token=ABCDEF123456&a=1").contains("ABCDEF123456"))
        XCTAssertTrue(LogRedactor.redact("GET /x?access_token=ABCDEF123456&a=1").contains("a=1"))
        for refresh in ["refresh_token=ZZZZ99999", "client-secret: QQQQ88888", "api_key=WWWW77777"] {
            XCTAssertFalse(LogRedactor.redact(refresh).contains(String(refresh.suffix(9))), refresh)
        }
        let mixed = "see tok%2DABCDEFGH%2D12345678%2Dxyz and %74ok-ABCDEFGH-12345678-xyz"
        XCTAssertEqual(LogRedactor.redact(mixed), "[redacted: encoded credential]")
        XCTAssertEqual(LogRedactor.redact("tok-ABC%2DDEFGH"), "tok-ABC%2DDEFGH", "a partial look-alike is not the secret")
    }
}

@MainActor
final class LogShipperGenerationTests: XCTestCase {
    func testServerChangedAThenBThenADuringAManualUploadStopsTheLaterBatch() async {
        let a = ServerConfig(url: "https://a.example", token: "token-a-123456", name: "A")
        let b = ServerConfig(url: "https://b.example", token: "token-b-123456", name: "B")
        var current: ServerConfig? = a
        let entries = (1...3).map { LogEntry(id: $0, text: "10:00:0\($0) " + String(repeating: "x", count: 2000)) }
        var sent = 0
        let shipper = LogShipper()
        shipper.config = { current }
        shipper.entries = { entries }
        shipper.send = { _, _ in
            sent += 1
            current = b
            shipper.serverChanged()
            current = a
            shipper.serverChanged()
        }
        let result = await shipper.sendNow()
        XCTAssertEqual(sent, 1, "no later batch goes to A after A -> B -> A")
        XCTAssertEqual(result, "Stopped")
    }

    func testManualUploadsAreCancelledByOptOutAndServerRemoval() async {
        let a = ServerConfig(url: "https://a.example", token: "token-a-123456", name: "A")
        let shipper = LogShipper()
        shipper.config = { a }
        shipper.entries = { [LogEntry(id: 1, text: "10:00:01 a")] }
        var started = false
        shipper.send = { _, _ in
            started = true
            try await Task.sleep(nanoseconds: 5_000_000_000)
        }
        let task = Task { await shipper.sendNow() }
        while !started { await Task.yield() }
        XCTAssertEqual(shipper.runningTaskCount, 1)
        shipper.serverChanged()
        let result = await task.value
        XCTAssertEqual(result, "Stopped")
        XCTAssertEqual(shipper.runningTaskCount, 0)
    }
}

final class SyncStutterTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testDownloadProgressIsThrottledToTenPerSecondAndTheLastByteAlwaysPasses() {
        var th = ProgressThrottle()
        var passed = 0
        for i in 0..<400 {   // 400 callbacks in 4 s (100 per second)
            let now = t0.addingTimeInterval(Double(i) * 0.01)
            if th.allow(at: now, final: false) { passed += 1 }
        }
        XCTAssertLessThanOrEqual(passed, 41)
        XCTAssertGreaterThanOrEqual(passed, 39)
        XCTAssertTrue(th.allow(at: t0.addingTimeInterval(4.001), final: true), "the final update is never dropped")
        th.reset()
        XCTAssertTrue(th.allow(at: t0, final: false), "a new file starts right away")
        XCTAssertFalse(th.allow(at: t0.addingTimeInterval(0.05), final: false))
        XCTAssertTrue(th.allow(at: t0.addingTimeInterval(0.1), final: false))
        XCTAssertTrue(th.allow(at: t0.addingTimeInterval(-5), final: false), "a clock set back never freezes it")
    }

    func testBulkDataIsNotAWakeWhileActiveOrTransferring() {
        typealias R = WakeRouting
        let k = R.kind
        XCTAssertEqual(k("6E400006-B5A3-F393-E0A9-E50E24DCCA9E", "6e400002-b5a3-f393-e0a9-e50e24dcca9e", "6E400006-B5A3-F393-E0A9-E50E24DCCA9E", "6E400004-B5A3-F393-E0A9-E50E24DCCA9E"), .fileData)
        XCTAssertEqual(k("6e400004-b5a3-f393-e0a9-e50e24dcca9e", "6E400002-B5A3-F393-E0A9-E50E24DCCA9E", "6E400006-B5A3-F393-E0A9-E50E24DCCA9E", "6E400004-B5A3-F393-E0A9-E50E24DCCA9E"), .liveAudio)
        XCTAssertEqual(k("6E400002-B5A3-F393-E0A9-E50E24DCCA9E", "6E400002-B5A3-F393-E0A9-E50E24DCCA9E", "6E400006-B5A3-F393-E0A9-E50E24DCCA9E", "6E400004-B5A3-F393-E0A9-E50E24DCCA9E"), .feedback)
        for kind in [R.Kind.fileData, .liveAudio] {
            XCTAssertFalse(R.signalsWake(kind, appActive: true, transferRunning: false), "\(kind) foreground")
            XCTAssertFalse(R.signalsWake(kind, appActive: false, transferRunning: true), "\(kind) during a transfer")
            XCTAssertTrue(R.signalsWake(kind, appActive: false, transferRunning: false), "\(kind) genuine background wake")
        }
        for kind in [R.Kind.feedback, .other] {
            XCTAssertTrue(R.signalsWake(kind, appActive: true, transferRunning: true), "heartbeat and feedback always count")
        }
    }

    func testContinuousActiveTrafficOpensNoWindowAndWritesNoSummaries() {
        var tracker = WakeTracker()
        var lines: [String] = []
        for i in 0..<5000 {
            if let s = tracker.wake(at: t0.addingTimeInterval(Double(i) * 0.01), source: "ble", state: "active", remaining: 1e9, extended: false) {
                lines.append(s)
            }
        }
        XCTAssertTrue(lines.isEmpty)
        XCTAssertNil(tracker.window, "no window while the app is active")
        XCTAssertNil(tracker.closeWindow())
    }

    func testBackgroundWakesStillMakeWindowsAndForegroundClosesThem() {
        var tracker = WakeTracker()
        XCTAssertNil(tracker.wake(at: t0, source: "B5", state: "background", remaining: 9, extended: false))
        tracker.tick(at: t0.addingTimeInterval(1), remaining: 8)
        XCTAssertNil(tracker.wake(at: t0.addingTimeInterval(2), source: "ble", state: "background", remaining: 7, extended: false))
        XCTAssertEqual(tracker.window?.wakes, 2)
        let line = tracker.closeWindow()
        XCTAssertNotNil(line)
        XCTAssertTrue(line?.contains("via B5") == true)
        XCTAssertNil(tracker.window)
        // an app that went active in between: a later active wake does not reopen anything
        XCTAssertNil(tracker.wake(at: t0.addingTimeInterval(60), source: "ble", state: "active", remaining: 9, extended: false))
        XCTAssertNil(tracker.window)
    }

    func testTheSnapshotThrottleCheckIsCheapAndComesFirst() {
        XCTAssertTrue(SnapshotLogPolicy.due(last: nil, now: t0))
        XCTAssertFalse(SnapshotLogPolicy.due(last: t0, now: t0.addingTimeInterval(9.9)))
        XCTAssertTrue(SnapshotLogPolicy.due(last: t0, now: t0.addingTimeInterval(10)))
        XCTAssertTrue(SnapshotLogPolicy.due(last: t0, now: t0.addingTimeInterval(-1)))
        XCTAssertEqual(SnapshotLogPolicy.shouldLog(heartbeat: true, callsEmpty: true, last: nil, now: t0),
                       SnapshotLogPolicy.due(last: nil, now: t0))
    }

    func testRowPercentComesFromTheLiveTransferOnlyForThatFile() {
        let live = TransferProgress(fileName: "a.asr", receivedBytes: 50, totalBytes: 200, bytesPerSecond: 1, etaSeconds: nil, fileIndex: 1, fileCount: 2)
        XCTAssertEqual(TransferProgressText.fraction(live, for: "a.asr", fallback: 0), 0.25)
        XCTAssertEqual(TransferProgressText.fraction(live, for: "b.asr", fallback: 0), 0, "another file keeps its own value")
        XCTAssertEqual(TransferProgressText.fraction(nil, for: "a.asr", fallback: 0.4), 0.4)
    }
}

final class PairingMarksTests: XCTestCase {
    typealias M = PairingMarksMath
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testPressesFillNeutralMarksAndNeverGoGreen() {
        XCTAssertEqual(M.fill(elapsed: -1, reduceMotion: false), 0)
        XCTAssertEqual(M.fill(elapsed: 0.15, reduceMotion: false), 0.5, accuracy: 1e-9)
        XCTAssertEqual(M.fill(elapsed: 5, reduceMotion: false), 1)
        XCTAssertEqual(M.fill(elapsed: 0.1, reduceMotion: true), 0.5, accuracy: 1e-9)
        for i in 0..<5 { XCTAssertEqual(M.green(index: i, elapsed: -1, reduceMotion: false), 0, "no success, no green") }
        XCTAssertEqual(M.morph(elapsed: -1, reduceMotion: false), 0)
    }

    func testPopIsSoftAndFinishesAndIsAbsentWithReduceMotion() {
        XCTAssertEqual(M.scale(elapsed: 0, reduceMotion: false), 1, accuracy: 1e-9)
        XCTAssertEqual(M.scale(elapsed: 0.35, reduceMotion: false), 1.10, accuracy: 1e-9)
        XCTAssertEqual(M.scale(elapsed: 0.7, reduceMotion: false), 1)
        XCTAssertEqual(M.scale(elapsed: 0.35, reduceMotion: true), 1)
    }

    func testOneGreenSweepThenTheSameMarksMorphIntoTheCheck() {
        XCTAssertEqual(M.green(index: 0, elapsed: 0.12, reduceMotion: false), 0.5, accuracy: 1e-9)
        XCTAssertEqual(M.green(index: 4, elapsed: 0.12, reduceMotion: false), 0, "left to right: the last mark waits")
        XCTAssertEqual(M.green(index: 4, elapsed: 0.5, reduceMotion: false), 1)
        XCTAssertEqual(M.morph(elapsed: 0.4, reduceMotion: false), 0, "the check forms only after the sweep started")
        XCTAssertEqual(M.morph(elapsed: 1.05, reduceMotion: false), 1, accuracy: 1e-9)
        XCTAssertEqual(M.morph(elapsed: 0.48 + 0.285, reduceMotion: false), 0.875, accuracy: 1e-9, "the board's ease-out cubic: 1 - (1 - 0.5)^3")
        XCTAssertEqual(M.total(reduceMotion: false), 1.05, accuracy: 1e-9)
        XCTAssertEqual(M.morph(elapsed: 0.05, reduceMotion: true), 0)
        XCTAssertEqual(M.morph(elapsed: 0.09, reduceMotion: true), 1, "Reduce Motion: the check at 90 ms")
        XCTAssertEqual(M.total(reduceMotion: true), 0.18, accuracy: 1e-9)
        XCTAssertEqual(M.green(index: 3, elapsed: 0.09, reduceMotion: true), 1, "Reduce Motion: no stagger")
    }

    func testGeometryStartsAsDotsAndEndsAsOneCheckPolyline() {
        for i in 0..<5 {
            let dot = M.segment(index: i, morph: 0)
            XCTAssertEqual(dot.x1, dot.x2)
            XCTAssertEqual(dot.y1, M.baseline)
            XCTAssertEqual(dot.y2, M.baseline)
            XCTAssertEqual(dot.x1, M.xs[i])
            let end = M.segment(index: i, morph: 1)
            XCTAssertEqual(end.x1, M.check[i].x)
            XCTAssertEqual(end.x2, M.check[i + 1].x)
        }
        for i in 0..<4 {
            XCTAssertEqual(M.segment(index: i, morph: 1).x2, M.segment(index: i + 1, morph: 1).x1, "the segments join")
            XCTAssertEqual(M.segment(index: i, morph: 1).y2, M.segment(index: i + 1, morph: 1).y1)
        }
        XCTAssertEqual(M.strokeWidth(morph: 0), 14)
        XCTAssertEqual(M.strokeWidth(morph: 1), 5)
    }

    func testReportedCountsOnlyTimeNewMarksAndAResetClearsLaterOnes() {
        var times: [Date?] = Array(repeating: nil, count: 5)
        times = M.updatedPressTimes(times, presses: 2, now: t0)
        XCTAssertEqual(times.compactMap { $0 }.count, 2)
        times = M.updatedPressTimes(times, presses: 2, now: t0.addingTimeInterval(1))
        XCTAssertEqual(times[0], t0, "a repeated count restarts nothing")
        times = M.updatedPressTimes(times, presses: 4, now: t0.addingTimeInterval(2))
        XCTAssertEqual(times[1], t0)
        XCTAssertEqual(times[3], t0.addingTimeInterval(2))
        times = M.updatedPressTimes(times, presses: 1, now: t0.addingTimeInterval(3))
        XCTAssertEqual(times.compactMap { $0 }.count, 1, "the device restarted the attempt")
        times = M.updatedPressTimes(times, presses: 99, now: t0.addingTimeInterval(4))
        XCTAssertEqual(times.compactMap { $0 }.count, 5, "clamped to five")
    }

    func testChargingIsShownByTheGlyphOnlyAndUSBHasAWord() {
        let both = ChargeIndicator(charging: true, usb: true)
        let charging = ChargeIndicator(charging: true, usb: false)
        let usb = ChargeIndicator(charging: false, usb: true)
        XCTAssertNil(charging.visibleText, "no \"Charging\" text")
        XCTAssertEqual(both.visibleText, "On USB")
        XCTAssertEqual(usb.visibleText, "On USB")
        XCTAssertEqual(charging.spokenText, "charging", "VoiceOver still says it")
        XCTAssertEqual(charging.symbol, "battery.100.bolt")
    }

    func testTheBatteryCopyChange() {
        XCTAssertEqual(Copy.Calls.settingsFooter, "Uses significantly more iPhone battery.")
    }
}

final class CardColorTests: XCTestCase {
    private func blob(_ s: String) -> [UInt8] { return Array(s.utf8) }

    func testTheTwoRealAdvertisements() {
        XCTAssertEqual(CardColorParser.parse(blob("SZDJiangRP300000A0000002YARP301162A39\r\n")), .black, "B20E")
        XCTAssertEqual(CardColorParser.parse(blob("SZDJiangRP300000A0000001YARP301163A39\r\n")), .silver, "ACC4")
    }

    func testTheLoggedB20EAdvertisementIsBlackAndKeysBySerial() throws {
        let hex = "53 5a 44 4a 69 61 6e 67 52 50 33 30 31 30 31 30 42 30 30 32 36 32 31 39 59 41 52 50 33 30 31 31 36 32 41 33 39 0d 0a"
        let bytes = hex.split(separator: " ").map { UInt8($0, radix: 16)! }
        XCTAssertEqual(CardColorParser.parse(bytes), .black)
        let adv = try XCTUnwrap(CardProtocol.decodeManufacturer(bytes))
        XCTAssertTrue(adv.known)
        let serial = try XCTUnwrap(CardMatcher.normalizeSerial(adv.serial))
        XCTAssertEqual(serial, "RP301010B0026219")
        var store = CardColorStore()
        store.detect(serial: serial, color: .black)
        XCTAssertEqual(store.effective("RP301010B0026219"), .black)
    }

    func testAutomaticColorLabel() {
        XCTAssertEqual(CardColorLabel.automatic(detected: nil), "Automatic (not detected yet)")
        XCTAssertEqual(CardColorLabel.automatic(detected: .black), "Automatic (Black)")
    }

    func testOrangeAndUnknownDigits() {
        XCTAssertEqual(CardColorParser.parse(blob("SZDJiangRP300000A0000003YARP301161A39\r\n")), .orange)
        for digit in ["0", "4", "9", "A", " "] {
            XCTAssertNil(CardColorParser.parse(blob("SZDJiangRP300000A0000003YARP30116\(digit)A39\r\n")), digit)
        }
    }

    func testMalformedInputsAreUnknownNeverACrash() {
        XCTAssertNil(CardColorParser.parse([]))
        XCTAssertNil(CardColorParser.parse(blob("SZDJiangRP300000A0000002")), "no device type")
        XCTAssertNil(CardColorParser.parse(blob("SZDJiangRP300000A0000002YARP30116")), "token cut before the digit")
        XCTAssertNil(CardColorParser.parse(blob("SZDJiangRP300000A0000002YXXXXXXXXXXXXXXXX")), "no ARP3 token")
        XCTAssertNil(CardColorParser.parse(Array(blob("SZDJiangRP300000A0000002YARP301162A39")) + [0xC3, 0xA9]), "not ASCII")
        XCTAssertNil(CardColorParser.parse(Array(repeating: 0xFF, count: 60)))
        XCTAssertNil(CardColorParser.parse(Array(repeating: UInt8(ascii: "A"), count: 5000)))
        XCTAssertNil(CardColorParser.parse(blob("ARP3")))
    }

    func testStoreDetectChooseAndForget() throws {
        var store = CardColorStore()
        XCTAssertNil(store.effective("S1"))
        XCTAssertTrue(store.detect(serial: "S1", color: .black))
        XCTAssertFalse(store.detect(serial: "S1", color: .black), "nothing to save")
        XCTAssertEqual(store.effective("S1"), .black)
        store.choose(serial: "S1", color: .orange)
        XCTAssertEqual(store.effective("S1"), .orange, "the manual choice wins")
        XCTAssertTrue(store.detect(serial: "S1", color: .silver))
        XCTAssertEqual(store.effective("S1"), .orange, "a later detection does not override it")
        store.choose(serial: "S1", color: nil)
        XCTAssertEqual(store.effective("S1"), .silver, "Automatic: the detected color")
        XCTAssertNil(store.effective(nil))
        let data = try JSONEncoder().encode(store)
        XCTAssertEqual(try JSONDecoder().decode(CardColorStore.self, from: data), store)
        store.forget(serial: "S1")
        XCTAssertNil(store.effective("S1"))
    }
}

final class SetupCopyTests: XCTestCase {
    private func model(_ stage: SetupStage, _ pairing: PairingPhase = .intro) -> SetupDeviceModel? {
        return SetupDeviceCopy.model(stage: stage, pairing: pairing, deviceName: "AI Note-B20E")
    }

    func testEveryDeviceStageHasTheBoardsCopy() {
        XCTAssertEqual(model(.searching)?.name, "Looking for devices…")
        XCTAssertEqual(model(.searching)?.title, "Keep your device nearby.")
        XCTAssertEqual(model(.searching)?.status, "Searching nearby")
        XCTAssertNil(model(.searching)?.action)
        let found = model(.found)
        XCTAssertEqual(found?.title, "Ready to connect.")
        XCTAssertEqual(found?.caption, "Connecting also starts pairing.")
        XCTAssertEqual(found?.status, "Device found")
        XCTAssertEqual(found?.action, .connect)
        XCTAssertEqual(model(.connectingDevice)?.title, "Connecting…")
        XCTAssertEqual(model(.connectingDevice)?.status, "Opening a secure connection")
    }

    func testPairingPhasesFillTheMarksFromDeviceReportsOnly() {
        let two = model(.pairing, .waiting(presses: 2))
        XCTAssertEqual(two?.title, "Press the device button 5 times.")
        XCTAssertEqual(two?.caption, "Press quickly, one after another.")
        XCTAssertEqual(two?.status, "2 of 5 presses")
        XCTAssertEqual(two?.presses, 2)
        XCTAssertFalse(two?.succeeded ?? true)
        XCTAssertEqual(model(.pairing, .waiting(presses: nil))?.presses, 0)
        XCTAssertEqual(model(.pairing, .waiting(presses: 99))?.presses, 5, "clamped")
        let auth = model(.pairing, .authenticating)
        XCTAssertEqual(auth?.status, "Waiting for device confirmation")
        XCTAssertEqual(auth?.presses, 5)
        XCTAssertFalse(auth?.succeeded ?? true, "five presses alone never turn green")
        let paired = model(.pairing, .success)
        XCTAssertEqual(paired?.title, "Device paired.")
        XCTAssertEqual(paired?.status, "Ready to sync.")
        XCTAssertEqual(paired?.action, .done)
        XCTAssertTrue(paired?.succeeded ?? false)
        XCTAssertFalse(paired?.canCancel ?? true, "Cancel goes away on success")
    }

    func testOneActivityIndicatorFollowsEveryWaitTheUserSits() {
        XCTAssertEqual(model(.searching)?.activity, true)
        XCTAssertEqual(model(.connectingDevice)?.activity, true)
        XCTAssertEqual(model(.pairing, .intro)?.activity, true)
        XCTAssertEqual(model(.pairing, .waiting(presses: nil))?.activity, true)
        XCTAssertEqual(model(.pairing, .waiting(presses: 2))?.activity, true)
        XCTAssertEqual(model(.pairing, .authenticating)?.activity, true, "provisioning")
        for settled in [model(.noneFound), model(.deviceError("x")), model(.deviceDone),
                        model(.pairing, .success), model(.pairing, .timedOut), model(.pairing, .refused), model(.pairing, .busy)] {
            XCTAssertEqual(settled?.activity, false, "\(String(describing: settled?.title))")
        }
    }

    func testNoPressCounterUntilTheDeviceAnswered() {
        for phase in [PairingPhase.intro, .waiting(presses: nil)] {
            let m = model(.pairing, phase)
            XCTAssertEqual(m?.title, "Connecting…")
            XCTAssertEqual(m?.status, "Opening a secure connection")
            XCTAssertEqual(m?.presses, 0)
        }
        XCTAssertEqual(model(.pairing, .waiting(presses: 0))?.status, "0 of 5 presses")
    }

    func testDeviceFoundOnlyOnceTheScanSettled() {
        let running = SetupDeviceCopy.model(stage: .found, pairing: .intro, deviceName: "N", scanSettled: false)
        XCTAssertEqual(running?.status, "Searching nearby")
        XCTAssertEqual(running?.activity, true)
        XCTAssertEqual(running?.action, .connect, "a found device can be connected while the search finishes")
        let settled = SetupDeviceCopy.model(stage: .found, pairing: .intro, deviceName: "N", scanSettled: true)
        XCTAssertEqual(settled?.status, "Device found")
        XCTAssertEqual(settled?.activity, false)
    }

    func testTheFirstSyncIsShownWithoutRemovingTheSuccessMark() {
        for (stage, phase) in [(SetupStage.pairing, PairingPhase.success), (.deviceDone, .intro)] {
            let m = SetupDeviceCopy.model(stage: stage, pairing: phase, deviceName: "N", syncing: true)
            XCTAssertEqual(m?.succeeded, true)
            XCTAssertEqual(m?.presses, 5)
            XCTAssertEqual(m?.activity, true)
            XCTAssertEqual(m?.status, "Syncing…")
            XCTAssertEqual(m?.action, .done)
        }
        XCTAssertEqual(SetupDeviceCopy.model(stage: .pairing, pairing: .timedOut, deviceName: "N", syncing: true)?.activity, false)
    }

    func testBusyOffersARetryNotASilentIntro() {
        let m = model(.pairing, .busy)
        XCTAssertEqual(m?.action, .tryAgain)
        XCTAssertEqual(m?.title, "Couldn’t start pairing.")
        XCTAssertEqual(m?.presses, 0)
    }

    func testTheCheckAndFillsNeverOutliveTheirPhase() {
        let now = Date()
        let latched = now.addingTimeInterval(-2)
        XCTAssertEqual(PairingMarksMath.successElapsed(succeeded: true, since: latched, now: now), 2, accuracy: 0.001)
        XCTAssertEqual(PairingMarksMath.successElapsed(succeeded: false, since: latched, now: now), -1,
                       "a stale latched time draws no check while the copy is a failure")
        XCTAssertEqual(PairingMarksMath.successElapsed(succeeded: true, since: nil, now: now), -1)
        XCTAssertEqual(PairingMarksMath.pressElapsed(index: 3, presses: 2, since: latched, now: now), -1)
        XCTAssertEqual(PairingMarksMath.pressElapsed(index: 1, presses: 2, since: latched, now: now), 2, accuracy: 0.001)
        for phase in [PairingPhase.timedOut, .refused, .busy] {
            let m = model(.pairing, phase)
            XCTAssertEqual(m?.succeeded, false)
            XCTAssertEqual(m?.presses, 0)
        }
    }

    func testDotsAreFilledEllipsesNotZeroLengthStrokes() {
        XCTAssertTrue(PairingMarksMath.isDot(morph: 0))
        XCTAssertFalse(PairingMarksMath.isDot(morph: 0.2))
        XCTAssertEqual(PairingMarksMath.dotRadius * 2, PairingMarksMath.strokeWidth(morph: 0), "same size as the old round-cap dot")
    }

    func testFailuresKeepTheDeviceAndOfferTryAgain() {
        for (phase, title) in [(PairingPhase.timedOut, "Pairing timed out."), (.refused, "Pairing declined.")] {
            let m = model(.pairing, phase)
            XCTAssertEqual(m?.title, title)
            XCTAssertEqual(m?.name, "AI Note-B20E")
            XCTAssertEqual(m?.action, .tryAgain)
            XCTAssertEqual(m?.status, "No success was reported")
            XCTAssertEqual(m?.presses, 0)
        }
        XCTAssertEqual(model(.deviceError("x"))?.caption, "x")
        XCTAssertEqual(model(.deviceDone)?.title, "Device added.")
    }

    func testServerStagesHaveNoDeviceModel() {
        for stage in [SetupStage.chooseServer, .scanServer, .manualServer, .confirmServer, .serverDone] {
            XCTAssertNil(model(stage), "\(stage)")
        }
    }

    func testNavigationTitleAndBack() {
        XCTAssertEqual(SetupDeviceCopy.navTitle(entry: .full, stage: .found), "Set Up OpenCardMic")
        XCTAssertEqual(SetupDeviceCopy.navTitle(entry: .pairAgain, stage: .pairing), "Pair Device")
        XCTAssertEqual(SetupDeviceCopy.navTitle(entry: .addDevice, stage: .searching), "Add Device")
        XCTAssertEqual(SetupDeviceCopy.navTitle(entry: .serverOnly, stage: .chooseServer), "Connect Server")
        XCTAssertTrue(SetupDeviceCopy.showsBack(stage: .manualServer))
        XCTAssertTrue(SetupDeviceCopy.showsBack(stage: .confirmServer))
        XCTAssertFalse(SetupDeviceCopy.showsBack(stage: .chooseServer))
        XCTAssertFalse(SetupDeviceCopy.showsBack(stage: .serverDone))
    }

    func testSheetHeightIsAtLeastTheBoardsShell() {
        XCTAssertEqual(SetupSheetHeight.detent(measured: 0), 490)
        XCTAssertEqual(SetupSheetHeight.detent(measured: 300), 490)
        XCTAssertEqual(SetupSheetHeight.detent(measured: 608), 608)
    }

    func testSheetHeightAddsTheBottomInsetOnceToTheMinimum() {
        XCTAssertEqual(SetupSheetHeight.detent(measured: 0, bottomInset: 34), 524)
        XCTAssertEqual(SetupSheetHeight.detent(measured: 300, bottomInset: 34), 524)
        XCTAssertEqual(SetupSheetHeight.detent(measured: 608, bottomInset: 34), 608, "the measurement already holds its inset")
    }

    func testUpdateSheetIsOneStableSurface() {
        let m = SheetDetentRule.updateMinimum
        XCTAssertEqual(m, 490)
        XCTAssertEqual(SheetDetentRule.stable(measured: 0, previous: 0, minimum: m, bottomInset: 34), 524)
        XCTAssertEqual(SheetDetentRule.stable(measured: 400, previous: 0, minimum: m, bottomInset: 34), 524, "short phases do not shrink the surface")
        XCTAssertEqual(SheetDetentRule.stable(measured: 600, previous: 524, minimum: m, bottomInset: 34), 600, "grows for real content")
        XCTAssertEqual(SheetDetentRule.stable(measured: 450, previous: 600, minimum: m, bottomInset: 34), 600, "and does not shrink back between phases")
    }

    func testHeroArtIs120AndNinetyAtAccessibilitySizes() {
        XCTAssertEqual(ArtMetrics.heroHeight(accessibility: false), 120)
        XCTAssertEqual(ArtMetrics.heroHeight(accessibility: true), 90)
    }
}

/// Firmware s9s (v99.29.36): B3 has a 6th byte, B4 takes exact lengths, `B4 <secs> 04` is the T1 hrtimer heartbeat, B8 pages.
final class HeartbeatT1Tests: XCTestCase {
    private let t1Version = FirmwareVersion(major: 99, minor: 29, patch: 36)
    private let capsT1 = DeviceCaps(version: 1, bits: 0xFF, maxVib: 4, maxLedDur: 0x96, flagMask: 0x05)

    func testB3SixByteReplyCarriesTheFlagMask() {
        let caps = DeviceCaps.parse([0x01, 0xFF, 0x04, 0x96, 0x05])
        XCTAssertEqual(caps?.flagMask, 0x05)
        XCTAssertEqual(caps?.supportsT1Heartbeat, true)
        XCTAssertEqual(caps?.pageDiagnostic, true)
        XCTAssertEqual(caps?.heartbeatFlags, true)
        let old = DeviceCaps.parse([0x01, 0x3F, 0x04, 0x96])
        XCTAssertNil(old?.flagMask, "the 5-byte reply of older firmware has no flag byte")
        XCTAssertEqual(old?.supportsT1Heartbeat, false)
        XCTAssertEqual(DeviceCaps.parse([0x01, 0xFF, 0x04, 0x96, 0x01])?.supportsT1Heartbeat, false, "legacy flag only")
        XCTAssertEqual(DeviceCaps.parse([0x01, 0x3F, 0x04, 0x96, 0x05])?.supportsT1Heartbeat, false, "bit 6 missing")
    }

    func testFrameChoicePerCapabilityAndVersion() {
        XCTAssertTrue(HeartbeatPolicy.usesT1(caps: capsT1, version: t1Version, wanted: 7))
        XCTAssertTrue(HeartbeatPolicy.usesT1(caps: capsT1, version: FirmwareVersion(major: 99, minor: 29, patch: 40), wanted: 7))
        XCTAssertFalse(HeartbeatPolicy.usesT1(caps: capsT1, version: FirmwareVersion(major: 99, minor: 29, patch: 35), wanted: 7),
                       "older than 99.29.36 keeps the legacy frame")
        XCTAssertFalse(HeartbeatPolicy.usesT1(caps: capsT1, version: nil, wanted: 7))
        XCTAssertFalse(HeartbeatPolicy.usesT1(caps: DeviceCaps(version: 1, bits: 0x3F, maxVib: 0, maxLedDur: 0), version: t1Version, wanted: 7))
        XCTAssertFalse(HeartbeatPolicy.usesT1(caps: capsT1, version: t1Version, wanted: 0), "switching off is always the 2-byte form")
        XCTAssertEqual(HeartbeatProtocol.encodeSet(seconds: 7), [0xB4, 7])
        XCTAssertEqual(HeartbeatProtocol.encodeSetT1(seconds: 7), [0xB4, 7, 0x04])
    }

    func testAllowlistPermitsExactlyTheT1ThreeByteForm() throws {
        XCTAssertNoThrow(try CardProtocol.validate([0xB4]))
        XCTAssertNoThrow(try CardProtocol.validate([0xB4, 0]))
        XCTAssertNoThrow(try CardProtocol.validate([0xB4, 7]))
        XCTAssertNoThrow(try CardProtocol.validate([0xB4, 7, 0x04]))
        XCTAssertThrowsError(try CardProtocol.validate([0xB4, 7, 0x02]), "keep-awake is never sent")
        XCTAssertThrowsError(try CardProtocol.validate([0xB4, 7, 0x01]))
        XCTAssertThrowsError(try CardProtocol.validate([0xB4, 7, 0x06]))
        XCTAssertThrowsError(try CardProtocol.validate([0xB4, 7, 0x04, 0x00]), "4 bytes: the card changes nothing")
        XCTAssertThrowsError(try CardProtocol.validate([0xB4, 0, 0x04]))
        XCTAssertThrowsError(try CardProtocol.validate([0xB4, 2, 0x04]))
        XCTAssertThrowsError(try CardProtocol.validate([0xB4, 61, 0x04]))
        XCTAssertNoThrow(try CardProtocol.validate([0xB8]))
        XCTAssertNoThrow(try CardProtocol.validate([0xB8, 2]))
        XCTAssertNoThrow(try CardProtocol.validate([0xB8, 3]))
        XCTAssertThrowsError(try CardProtocol.validate([0xB8, 4]))
        XCTAssertThrowsError(try CardProtocol.validate([0xB8, 0, 0]))
    }

    private func run(reply: [UInt8]?, caps: DeviceCaps? = nil, version: FirmwareVersion? = nil, wanted: UInt8 = 7)
        async -> (HeartbeatConfigurator.Outcome, [[UInt8]]) {
        final class Box { var sent: [[UInt8]] = [] }
        let box = Box()
        let cfg = HeartbeatConfigurator(exchange: { frame, _ in box.sent.append(frame); return reply })
        let o = await cfg.apply(knowledge: .lockCapable, caps: caps ?? capsT1, version: version ?? t1Version, wanted: wanted)
        return (o, box.sent)
    }

    func testT1SetIsConfirmedOnlyByTheEchoedFlag() async {
        let ok = await run(reply: [7, 0x01, 0x04])
        XCTAssertEqual(ok.0, .confirmed(7))
        XCTAssertEqual(ok.1, [[0xB4, 7, 0x04]])
        let wrongMode = await run(reply: [7, 0x01, 0x01])
        XCTAssertEqual(wrongMode.0, .notConfirmed, "the card ran the legacy timer, not T1")
    }

    func testOtaPendingIsATryAgainLaterNotAnError() async {
        let r = await run(reply: [0, 0x02, 0x04])
        XCTAssertEqual(r.0, .otaPending)
        XCTAssertEqual(r.1.count, 1, "no retry loop")
        let legacy = await run(reply: [0, 0x02], caps: DeviceCaps(version: 1, bits: 0x3F, maxVib: 4, maxLedDur: 0x96), version: FirmwareVersion(major: 99, minor: 29, patch: 30))
        XCTAssertEqual(legacy.0, .otaPending)
        XCTAssertEqual(legacy.1, [[0xB4, 7]])
    }

    func testFaultStatusMeansTheCardStoppedTheHeartbeat() async {
        let r = await run(reply: [0, 0x04])
        XCTAssertEqual(r.0, .stoppedByFault)
        XCTAssertEqual(HeartbeatProtocol.Reply.parse([0, 0x04])?.faulted, true)
        XCTAssertEqual(HeartbeatProtocol.Reply.parse([7, 0x01, 0x04])?.isOK, true)
        XCTAssertEqual(HeartbeatProtocol.Reply.parse([0, 0x05, 0x02])?.flagRefused, true)
        XCTAssertNil(HeartbeatProtocol.Reply.parse([7]))
    }

    func testARefusedFlagFallsBackToTheLegacyFrameOnce() async {
        final class Box { var sent: [[UInt8]] = [] }
        let box = Box()
        let cfg = HeartbeatConfigurator(exchange: { frame, _ in
            box.sent.append(frame)
            return frame.count == 3 ? [0, 0x05, frame[2]] : [frame[1], 0x01]
        })
        let o = await cfg.apply(knowledge: .lockCapable, caps: capsT1, version: t1Version, wanted: 7)
        XCTAssertEqual(o, .confirmed(7))
        XCTAssertEqual(box.sent, [[0xB4, 7, 0x04], [0xB4, 7]])
    }

    func testDeclinedStillMeansB4ZeroZeroForBothForms() {
        XCTAssertTrue(HeartbeatProtocol.unavailable(reply: [0, 0], requested: 7))
        XCTAssertTrue(HeartbeatProtocol.unavailable(reply: [0, 0, 0x04], requested: 7, flags: 0x04))
        XCTAssertFalse(HeartbeatProtocol.unavailable(reply: [0, 0, 0x04], requested: 7), "a 2-byte request never gets a flags byte")
        XCTAssertFalse(HeartbeatProtocol.unavailable(reply: [0, 0x04, 0x04], requested: 7))
        XCTAssertFalse(HeartbeatProtocol.unavailable(reply: [0, 0], requested: 0))
    }

    // MARK: B8

    private func page(_ n: UInt8, _ bytes: [UInt8]) -> [UInt8] {
        var p: [UInt8] = [2, n] + bytes
        while p.count < 19 { p.append(0) }
        return p
    }

    func testB8PageZeroParsesUptimeClocksAndFlags() {
        let uptime: [UInt8] = [0x10, 0x27, 0, 0]            // 10000 ms
        let ticks: [UInt8] = [0x00, 0x00, 0x01, 0x00]       // 65536
        let pmu: [UInt8] = [0x2A, 0, 0, 0]
        let p = page(0, [0x61] + uptime + ticks + pmu + [0, 0, 3, 1])
        guard case .clock(let c)? = CardDiagPages.parse(p) else { return XCTFail() }
        XCTAssertEqual(c.uptimeMs, 10000)
        XCTAssertEqual(c.compensatedTicks, 65536)
        XCTAssertEqual(c.pmu8Hz, 42)
        XCTAssertTrue(c.armed)
        XCTAssertFalse(c.legacyMode, "mode T1")
        XCTAssertTrue(c.alive)
        XCTAssertEqual(c.wakeLockPartial, 3)
        XCTAssertEqual(c.wakeLockFull, 1)
        XCTAssertTrue(CardDiagPages.line(.clock(c), reason: "foreground").contains("mode=T1"))
    }

    func testB8PageOneCountersAndStopReason() {
        let p = page(1, [7, 5, 0, 4, 0, 4, 0, 4, 0, 4, 0, 1, 0, 2, 0, 3, 0])
        guard case .counters(let k)? = CardDiagPages.parse(p) else { return XCTFail() }
        XCTAssertEqual(k.stopReason, 7)
        XCTAssertEqual([k.arm, k.fire, k.submit, k.worker, k.send, k.rearmFail, k.isrSkip, k.stale], [5, 4, 4, 4, 4, 1, 2, 3])
        XCTAssertTrue(CardDiagPages.line(.counters(k), reason: "x").contains("T1 callback found the work busy"))
    }

    func testB8PageTwoFaultOtaAndGeneration() {
        let p = page(2, [9, 0, 1, 4, 0] + [UInt8](repeating: 0, count: 7) + [0, 2, 1, 0, 0x04, 6])
        // layout: lastErr pending file fault stopFail, 7 wake-lock counts, ota phase isrFail(2) flags gen
        guard case .status(let s)? = CardDiagPages.parse(p) else { return XCTFail() }
        XCTAssertEqual(s.lastError, 9)
        XCTAssertFalse(s.otaPending)
        XCTAssertTrue(s.otaFileOpen)
        XCTAssertEqual(s.fault, 4)
        XCTAssertEqual(s.otaPhase, 0)
    }

    func testB8UnknownPageAndShortReplies() {
        XCTAssertEqual(CardDiagPages.parse([2, 3, 0xFF]), .unknown(page: 3))
        XCTAssertNil(CardDiagPages.parse([2, 0, 1]))
        XCTAssertNil(CardDiagPages.parse(nil))
        XCTAssertTrue(CardDiagPages.mayRead(knowledge: .lockCapable, caps: capsT1))
        XCTAssertFalse(CardDiagPages.mayRead(knowledge: .stock, caps: capsT1))
        XCTAssertFalse(CardDiagPages.mayRead(knowledge: .lockCapable, caps: DeviceCaps(version: 1, bits: 0x3F, maxVib: 0, maxLedDur: 0)))
        XCTAssertEqual(CardDiagPages.encode(page: 2), [0xB8, 2])
    }
}
