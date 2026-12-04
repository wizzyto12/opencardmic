import Foundation

/// How the app learns that a call started or ended while it is in the background.
enum CallDetectionMethod: String, CaseIterable, Equatable {
    /// The silent-audio keep-alive: the app never suspends. Most reliable, highest battery.
    case backgroundAudio
    /// The device sends a BLE notification every N seconds; iOS wakes the suspended app for it and the app reads the
    /// current calls. No silent audio.
    case deviceHeartbeat
    /// Incoming-call alerts from iOS through ANCS. The firmware is not ready: shown, not selectable.
    case ancs

    var isSelectable: Bool { return self != .ancs }
    var title: String {
        switch self {
        case .backgroundAudio: return Copy.Detection.audioTitle
        case .deviceHeartbeat: return Copy.Detection.heartbeatTitle
        case .ancs: return Copy.Detection.ancsTitle
        }
    }
    var footer: String {
        switch self {
        case .backgroundAudio: return Copy.Detection.audioFooter
        case .deviceHeartbeat: return Copy.Detection.heartbeatFooter
        case .ancs: return Copy.Detection.ancsFooter
        }
    }
}

enum HeartbeatInterval {
    static let range = 3...60
    static let `default` = 5

    static func clamp(_ seconds: Int) -> Int { return min(range.upperBound, max(range.lowerBound, seconds)) }
    static func label(_ seconds: Int) -> String { return "Every \(clamp(seconds)) s" }
}

/// What the device reports in the B3 reply `ver caps maxVib maxLedDur`.
struct DeviceCaps: Equatable {
    var version: UInt8
    var bits: UInt8
    var maxVib: UInt8
    var maxLedDur: UInt8
    /// B3 payload byte 5 (firmware s9q and later, a 6-byte reply): the B4 flag bits the card accepts. nil on shorter replies.
    var flagMask: UInt8? = nil
    /// B3 payload byte 6 (firmware s9u and later, a 7-byte reply): the cue capabilities. nil on shorter replies.
    var cueMask: UInt8? = nil

    /// The cue bits with an absent byte read as none.
    var cues: UInt8 { return cueMask ?? 0 }
    /// B2 modes 3 (one flash every 2 s) and 4 (double flash every 2 s).
    var cueSlowModes: Bool { return cues & 0x01 != 0 }
    /// B1 id 4: three short buzzes.
    var cueThreeBuzz: Bool { return cues & 0x02 != 0 }
    /// The card plays its own cues for pairing and OTA; the app must not repeat the update-failure cue.
    var cueAutonomous: Bool { return cues & 0x04 != 0 }

    var haptics: Bool { return bits & 0x01 != 0 }
    var vibrate: Bool { return bits & 0x02 != 0 }
    var led: Bool { return bits & 0x04 != 0 }
    var heartbeat: Bool { return bits & 0x08 != 0 }
    /// The RTC holds exactly what E5 sends (firmware s9a and later): do not pre-shift the clock.
    var localClock: Bool { return bits & 0x10 != 0 }
    /// Bit 5 (s9o+): the B7 diagnostic exists. Not used yet; unknown bits never change behaviour.
    var diagnostic: Bool { return bits & 0x20 != 0 }
    /// Bit 6 (s9p+): B4 takes a flags byte. Bit 7: the B8 diagnostic pages exist.
    var heartbeatFlags: Bool { return bits & 0x40 != 0 }
    var pageDiagnostic: Bool { return bits & 0x80 != 0 }
    /// The card accepts `B4 <secs> 04` (T1 hrtimer): bit 6 and the 0x04 bit of the accepted-flags byte.
    var supportsT1Heartbeat: Bool { return heartbeatFlags && (flagMask ?? 0) & HeartbeatProtocol.flagT1 != 0 }

    /// Payload without the opcode.
    static func parse(_ payload: [UInt8]?) -> DeviceCaps? {
        guard let p = payload, p.count >= 2 else { return nil }
        return DeviceCaps(version: p[0], bits: p[1], maxVib: p.count > 2 ? p[2] : 0, maxLedDur: p.count > 3 ? p[3] : 0,
                          flagMask: p.count > 4 ? p[4] : nil, cueMask: p.count > 5 ? p[5] : nil)
    }
}

/// The heartbeat notification `B5 seq rec_state battery` (payload without the opcode).
struct HeartbeatFrame: Equatable {
    var seq: UInt8
    var recState: UInt8
    var battery: UInt8

    static func parse(_ payload: [UInt8]) -> HeartbeatFrame? {
        guard payload.count >= 3 else { return nil }
        return HeartbeatFrame(seq: payload[0], recState: payload[1], battery: payload[2])
    }
}

/// seq starts at 0 on each B4 set, wraps at 256 and advances even when a send failed, so a gap is a missed beat.
struct HeartbeatTracker {
    private var last: UInt8?

    mutating func reset() { last = nil }

    /// Beats missed between the previous frame and this one (0 for the first frame after a reset).
    mutating func observe(_ f: HeartbeatFrame) -> Int {
        defer { last = f.seq }
        guard let l = last else { return 0 }
        return Int(f.seq &- l &- 1)
    }
}

enum HeartbeatProtocol {
    static let opHeartbeat: UInt8 = 0xB5
    static let opInterval: UInt8 = 0xB4
    /// B4 flag bit: the vendor T1 hrtimer, which keeps beating while the card sleeps on battery.
    static let flagT1: UInt8 = 0x04
    /// Keep-awake. Refused by the card and never sent by the app.
    static let flagKeepAwake: UInt8 = 0x02
    /// Lengths are exact on the card: 1 byte = query, 2 = legacy set, 3 = set with flags, 4 or more = invalid.
    static func encodeSet(seconds: UInt8) -> [UInt8] { return [opInterval, seconds] }
    static func encodeSetT1(seconds: UInt8) -> [UInt8] { return [opInterval, seconds, flagT1] }
    static func encodeQuery() -> [UInt8] { return [opInterval] }

    /// Reply `B4 period status [flags]` (payload without the opcode).
    struct Reply: Equatable {
        var period: UInt8
        var status: UInt8
        var flags: UInt8?

        static func parse(_ payload: [UInt8]?) -> Reply? {
            guard let p = payload, p.count >= 2 else { return nil }
            return Reply(period: p[0], status: p[1], flags: p.count > 2 ? p[2] : nil)
        }

        var isOK: Bool { return status == 0x01 }
        /// 02: a firmware update is pending or open; the card takes no heartbeat now. Try again later.
        var otaPending: Bool { return status == 0x02 }
        /// 04: the card stopped the heartbeat after a fault (`b4 00 04`); B8 holds the reason.
        var faulted: Bool { return status == 0x04 }
        /// 05: the flag bits aren't supported; nothing was changed.
        var flagRefused: Bool { return status == 0x05 }
    }

    /// Reply `B4 secs status` (payload without the opcode); status 01 ok, 00 refused.
    /// `b4 00 00` to a non-zero request: the card can't arm the heartbeat now (s9n+: after an unclean restart, until a
    /// later connection). Only this exact reply counts; anything else stays "not confirmed".
    static func unavailable(reply: [UInt8]?, requested: UInt8, flags: UInt8? = nil) -> Bool {
        guard requested != 0, let r = Reply.parse(reply) else { return false }
        return r.period == 0 && r.status == 0x00 && (flags != nil || reply?.count == 2)
    }

    /// `flags`: the flags byte that was sent, if any; the 3-byte reply must echo it.
    static func confirmed(reply: [UInt8]?, seconds: UInt8, flags: UInt8? = nil) -> Bool {
        guard let r = Reply.parse(reply) else { return false }
        if let f = flags, r.flags != f { return false }
        return r.period == seconds && r.isOK
    }
}

enum HeartbeatPolicy {
    /// Seconds the device should beat: the interval when calls are recorded with the heartbeat method, otherwise 0
    /// (off), so a device left on from an earlier setting is switched off again.
    static func wantedSeconds(enabled: Bool, method: CallDetectionMethod, interval: Int) -> UInt8 {
        guard enabled, method == .deviceHeartbeat else { return 0 }
        return UInt8(HeartbeatInterval.clamp(interval))
    }

    /// Whether B4 may be sent at all: never to a device that isn't lock-capable, never to one that doesn't report
    /// caps bit3 (heartbeat).
    /// Firmware s8a/s8b can hang while the heartbeat runs (blocking send path); the fix is in s9c and later. So the
    /// heartbeat needs caps bit3 (heartbeat) AND bit4 (local clock, from s9a on) AND a firmware of at least 99.29.20.
    /// An unknown or unparseable version counts as too old.
    static let minFirmware = FirmwareVersion(major: 99, minor: 29, patch: 20)
    static let requiredCaps: UInt8 = 0x18

    static func supported(knowledge: LockKnowledge, capabilityBits: UInt8?, version: FirmwareVersion?) -> Bool {
        guard knowledge == .lockCapable, let bits = capabilityBits, bits & requiredCaps == requiredCaps,
              let v = version else { return false }
        return v >= minFirmware
    }

    /// First firmware that runs the T1 hrtimer heartbeat in the form the app sends (s9s).
    static let minT1Firmware = FirmwareVersion(major: 99, minor: 29, patch: 36)

    /// `B4 <secs> 04` only for a card that advertises T1 (B3 bit 6 and flag byte 0x04) on firmware 99.29.36 or later;
    /// everything else, including every older firmware, gets the 2-byte legacy form. Switching off is always legacy.
    static func usesT1(caps: DeviceCaps?, version: FirmwareVersion?, wanted: UInt8) -> Bool {
        guard wanted != 0, caps?.supportsT1Heartbeat == true, let v = version else { return false }
        return v >= minT1Firmware
    }

    /// Whether any B4 may be sent at all (also B4 00: it is unnecessary on firmware that can't run the heartbeat).
    static func mayConfigure(knowledge: LockKnowledge, caps: DeviceCaps?, version: FirmwareVersion?) -> Bool {
        return supported(knowledge: knowledge, capabilityBits: caps?.bits, version: version)
    }

    /// The row in Settings: offered only when the connected device reports the heartbeat capability.
    static func isOffered(knowledge: LockKnowledge, capabilityBits: UInt8?, version: FirmwareVersion?) -> Bool {
        return supported(knowledge: knowledge, capabilityBits: capabilityBits, version: version)
    }
}

/// Sends B4 and checks the answer. The exchange is injected so it can be tested without a device.
struct HeartbeatConfigurator {
    /// Frame and the opcode of the expected reply; returns the reply payload without the opcode, nil when silent.
    var exchange: ([UInt8], UInt8) async throws -> [UInt8]?

    enum Outcome: Equatable {
        case skipped
        case confirmed(UInt8)
        case notConfirmed
        /// `b4 00 00`: the card declines the heartbeat. A notice only, no fallback and no retry.
        case unavailable
        /// Status 02: a firmware update is pending. Not an error; asked again at the next foreground or connect.
        case otaPending
        /// Status 04: the card had stopped the heartbeat after a fault (`b4 00 04`).
        case stoppedByFault
    }

    /// A lost reply (silence) is asked again once; an explicit refusal (`status 00`) is not repeated.
    var attempts = 2

    func apply(knowledge: LockKnowledge, caps: DeviceCaps?, version: FirmwareVersion?, wanted: UInt8) async -> Outcome {
        guard HeartbeatPolicy.mayConfigure(knowledge: knowledge, caps: caps, version: version) else { return .skipped }
        if HeartbeatPolicy.usesT1(caps: caps, version: version, wanted: wanted) {
            let outcome = await send(HeartbeatProtocol.encodeSetT1(seconds: wanted), wanted: wanted, flags: HeartbeatProtocol.flagT1)
            if case .flagRefusedFallback = outcome {
                return await send(HeartbeatProtocol.encodeSet(seconds: wanted), wanted: wanted, flags: nil).result
            }
            return outcome.result
        }
        return await send(HeartbeatProtocol.encodeSet(seconds: wanted), wanted: wanted, flags: nil).result
    }

    private enum Step {
        case done(Outcome)
        case flagRefusedFallback
        var result: Outcome {
            switch self {
            case .done(let o): return o
            case .flagRefusedFallback: return .notConfirmed
            }
        }
    }

    private func send(_ frame: [UInt8], wanted: UInt8, flags: UInt8?) async -> Step {
        for _ in 0..<max(1, attempts) {
            guard let payload = (try? await exchange(frame, HeartbeatProtocol.opInterval)) ?? nil else { continue }
            if HeartbeatProtocol.unavailable(reply: payload, requested: wanted, flags: flags) { return .done(.unavailable) }
            guard let reply = HeartbeatProtocol.Reply.parse(payload) else { return .done(.notConfirmed) }
            if reply.otaPending { return .done(.otaPending) }
            if reply.faulted { return .done(.stoppedByFault) }
            if reply.flagRefused { return flags != nil ? .flagRefusedFallback : .done(.notConfirmed) }
            return .done(HeartbeatProtocol.confirmed(reply: payload, seconds: wanted, flags: flags) ? .confirmed(wanted) : .notConfirmed)
        }
        return .done(.notConfirmed)
    }
}

/// What a wake of the app (any characteristic update) has to do about calls. The call-recording machine decides; this
/// only says whether the decision needs the device at all.
enum WakeReconcile {
    /// The active-call count came from CXCallObserver.calls just now. A call that began and ended between two wakes was
    /// never seen: nothing is started for it and nothing is pending.
    static func action(machine: inout CallRecordingMachine, enabled: Bool, released: Bool, activeCalls: Int,
                       device: RecordState?) -> CallAction {
        return machine.decide(enabled: enabled, released: released, activeCalls: activeCalls, device: device)
    }
}

/// One compact log line per call, so the detection methods can be compared from the Logs.
struct CallTelemetry {
    private(set) var method: CallDetectionMethod = .backgroundAudio
    private(set) var callStart: Date?
    private(set) var firstWake: Date?
    private(set) var recordingStart: Date?

    var isOpen: Bool { return callStart != nil }

    mutating func callStarted(method: CallDetectionMethod, at: Date) {
        guard callStart == nil else { return }
        self.method = method
        callStart = at
        firstWake = nil
        recordingStart = nil
    }

    /// The first wake after the call began (a wake that merely repeats is ignored).
    mutating func woke(at: Date) {
        guard callStart != nil, firstWake == nil else { return }
        firstWake = at
    }

    /// Returns the line once, when the recording has started for this call.
    mutating func recordingStarted(at: Date) -> String? {
        guard let start = callStart, recordingStart == nil else { return nil }
        recordingStart = at
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss"
        clock.locale = Locale(identifier: "en_US_POSIX")
        func secs(_ d: Date?) -> String { return d.map { String(format: "+%.1fs", max(0, $0.timeIntervalSince(start))) } ?? "none" }
        return "Call telemetry: method=\(method.rawValue) start=\(clock.string(from: start)) wake=\(secs(firstWake)) "
            + "rec=\(secs(at)) latency=\(String(format: "%.1fs", max(0, at.timeIntervalSince(start))))"
    }

    mutating func callEnded() {
        callStart = nil
        firstWake = nil
        recordingStart = nil
    }
}

enum BatterySamplePolicy {
    static let interval: TimeInterval = 3600

    /// Once on every foreground, and otherwise at most once an hour (checked on wakes and timer ticks).
    static func shouldSample(last: Date?, now: Date, foreground: Bool) -> Bool {
        if foreground { return true }
        guard let last = last else { return true }
        return now.timeIntervalSince(last) >= interval || now < last
    }

    static func line(method: CallDetectionMethod, level: Float, charging: Bool) -> String {
        let percent = level < 0 ? "unknown" : "\(Int((level * 100).rounded()))%"
        return "Battery sample: method=\(method.rawValue) level=\(percent) charging=\(charging ? "yes" : "no")"
    }
}

/// Work that must run once the link is really open (after the unlock and the handshake), not while it is being opened:
/// the configurators check `isOpen`, so running them earlier silently sends nothing.
struct PostUnlockSequence {
    var steps: [() async -> Void]

    /// Runs the steps in order. False (nothing run) while the link is not open.
    @discardableResult
    func run(isOpen: Bool) async -> Bool {
        guard isOpen else { return false }
        for step in steps { await step() }
        return true
    }
}

/// Which wakes reconcile the calls. A heartbeat frame is the intended trigger and always does; any other characteristic
/// update is throttled so a burst of replies does not re-run the reconcile.
enum WakePolicy {
    static let genericThrottle: TimeInterval = 1

    static func shouldReconcile(isHeartbeat: Bool, last: Date, now: Date) -> Bool {
        if isHeartbeat { return true }
        return now.timeIntervalSince(last) >= genericThrottle || now < last
    }
}

/// E5 and its capability read. On every connect after the unlock: B3 first (only for lock-capable devices, never for a
/// stock card), then E5 with the epoch the firmware expects.
struct ClockSetter {
    var knowledge: LockKnowledge
    /// Capability bits remembered from an earlier connection (nil: never read).
    var cachedBits: UInt8?
    var queryCaps: () async -> DeviceCaps?
    /// Sends E5 for `localClock`.
    var sendClock: (Bool) async throws -> Void

    /// A stock card is never asked B3. An older lock firmware that stayed silent before (bits 0) is not asked again until
    /// its version changes (the caller re-checks after the 24 read); one that answered is asked again, because the
    /// firmware may have been updated since.
    var shouldQueryCaps: Bool {
        guard knowledge == .lockCapable else { return false }
        return cachedBits != 0
    }

    /// Returns whether E5 carried local time.
    @discardableResult
    func run() async throws -> Bool {
        var local = false
        if shouldQueryCaps { local = (await queryCaps())?.localClock == true }
        else if knowledge == .lockCapable, let bits = cachedBits { local = DeviceCaps(version: 0, bits: bits, maxVib: 0, maxLedDur: 0).localClock }
        try await sendClock(local)
        return local
    }

    /// After the 24 read shows a different firmware than the capabilities were read on: read B3 again and resend E5 when
    /// the clock convention changed (an OTA to s9a that was set with the old formula).
    static func needsResend(usedLocal: Bool, nowLocal: Bool) -> Bool { return usedLocal != nowLocal }
}

enum ClockCheck {
    static let waitAfterClock: Double = 1.2
    static let toleranceSeconds = 5

    /// The device's RTC (B6) against what E5 should have set: "now + zone offset" on s9a. Positive: the device is ahead.
    static func skew(deviceEpoch: UInt32, now: Date, timeZone: TimeZone) -> Int {
        let expected = Int(now.timeIntervalSince1970) + timeZone.secondsFromGMT(for: now)
        return Int(deviceEpoch) - expected
    }

    static func isOff(skew: Int) -> Bool { return abs(skew) > toleranceSeconds }
}

/// Whether the device card should say that calls can't be detected: the heartbeat is the chosen method and the card
/// declined it on this connection. Cleared by the next `b4 <secs> 01`, and when another method is chosen.
enum HeartbeatNotice {
    static func visible(declined: Bool, method: CallDetectionMethod, recordCalls: Bool) -> Bool {
        return declined && recordCalls && method == .deviceHeartbeat
    }
}
