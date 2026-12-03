import Foundation

/// Restarting a card whose firmware is stuck (vendor commands stop answering while A3 still does). Firmware s9g and later
/// (99.29.26+) restarts on `AF 52 42` from an unlocked link, after replying `af 01`.
enum DeviceRestart {
    static let opRestart: UInt8 = 0xAF
    static let magic: [UInt8] = [0x52, 0x42]
    static let frame: [UInt8] = [0xAF, 0x52, 0x42]
    static let minFirmware = FirmwareVersion(major: 99, minor: 29, patch: 26)
    /// The card resets before it answers the ATT write, so a dropped link within this long counts as success.
    static let successWindow: Double = 2
    /// How long a running recording is given to stop (02 00) before the restart goes ahead anyway.
    static let stopWait: Double = 3
    static let reconnectBudget: TimeInterval = 90

    /// Only lock-capable cards on 99.29.24 or newer know the command; an unknown version counts as too old.
    static func supported(knowledge: LockKnowledge, version: FirmwareVersion?) -> Bool {
        guard knowledge == .lockCapable, let v = version else { return false }
        return v >= minFirmware
    }

    /// Reply `af 01` (opcode removed): the card restarts.
    static func confirmed(reply: [UInt8]?) -> Bool { return reply == [0x01] }
    /// Reply `af 00`: refused because a firmware update is still open on the card.
    static func refusedUpdateOpen(reply: [UInt8]?) -> Bool { return reply == [0x00] }

    /// No restart within this long after the app sent E6 (the card is applying or has just applied an update).
    static let quietAfterInstall: TimeInterval = 60

    /// The write is sent without response when the characteristic allows it: there is no ATT response to wait for.
    static func prefersWithoutResponse(_ opcode: UInt8) -> Bool { return opcode == opRestart }
}

/// "The card is stuck": it answers the lock probe A3 but neither battery (E1) nor, when unlocked, the vendor status (24).
enum StuckDetector {
    static func isStuck(a3Answered: Bool, batteryAnswered: Bool, statusAnswered: Bool, locked: Bool) -> Bool {
        guard a3Answered, !batteryAnswered else { return false }
        return locked || !statusAnswered
    }
}

/// The link-retry budget for "stuck": a flaky radio looks the same for a moment, so it is retried before the prompt shows.
enum StuckRetry {
    static let budget: TimeInterval = 20
    static func shouldRetry(elapsed: TimeInterval) -> Bool { return elapsed < budget }
}

/// What the UI shows for a card that isn't responding.
enum StuckAdvice: Equatable {
    case restartButton
    case holdTheButton

    static func advice(knowledge: LockKnowledge, version: FirmwareVersion?) -> StuckAdvice {
        return DeviceRestart.supported(knowledge: knowledge, version: version) ? .restartButton : .holdTheButton
    }
}

/// The restart sequence with its I/O injected, so the order and the success rules can be tested.
struct DeviceRestarter {
    enum Signal: Equatable {
        case reply([UInt8])
        case linkDropped
        case nothing
    }

    /// The record state, nil when the card doesn't answer (it may be stuck).
    var recordState: () async -> RecordState?
    /// `02 00`; failures are ignored.
    var stopRecording: () async -> Void
    /// Sends `AF 52 42` and reports what happened within `successWindow`.
    var sendRestart: () async -> Signal
    var sleep: (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }

    enum Result: Equatable {
        case restarted
        case notConfirmed
        /// `af 00`: a firmware update is open on the card. Not retried.
        case updateOpen
    }

    func run() async -> Result {
        if let state = await recordState(), !state.isIdle {
            await stopRecording()
            var waited = 0.0
            while waited < DeviceRestart.stopWait {
                await sleep(0.5)
                waited += 0.5
                if let s = await recordState(), s.isIdle { break }
                // no answer: the card may be stuck; the confirmation already said a recording may be lost
            }
        }
        switch await sendRestart() {
        case .reply(let payload):
            if DeviceRestart.confirmed(reply: payload) { return .restarted }
            return DeviceRestart.refusedUpdateOpen(reply: payload) ? .updateOpen : .notConfirmed
        case .linkDropped: return .restarted
        case .nothing: return .notConfirmed
        }
    }
}

/// `0E` (read only) reports the card's record mode: `0e <mode>`. A card left in stream mode (10) writes no files, so it is
/// put back to local (`0D 01`). Mode 11 (realtime) is reset too while live audio is unavailable.
enum RecordModeRecovery {
    static let opQuery: UInt8 = 0x0E

    static func parse(reply: [UInt8]?) -> UInt8? {
        guard let r = reply, let m = r.first else { return nil }
        return m
    }

    static func needsReset(mode: UInt8?, liveAvailable: Bool = LiveAudio.available) -> Bool {
        guard let m = mode else { return false }
        if m == LiveAudio.forbiddenMode { return true }
        return m == LiveAudio.modeStream && !liveAvailable
    }
}

enum RestartPhase: Equatable {
    case idle
    case restarting
    case failed(String)
}

/// The time the app last sent E6 to each device, so a restart is not offered or sent right after an install.
enum RestartGuard {
    static func blocked(lastE6: Date?, now: Date) -> Bool {
        guard let t = lastE6 else { return false }
        let age = now.timeIntervalSince(t)
        return age < DeviceRestart.quietAfterInstall && age > -5     // a clock set back is not "recent"
    }

    static func decode(_ raw: [String: Double]?) -> [String: Date] {
        return (raw ?? [:]).mapValues { Date(timeIntervalSince1970: $0) }
    }

    static func encode(_ dates: [String: Date]) -> [String: Double] {
        return dates.mapValues { $0.timeIntervalSince1970 }
    }
}
