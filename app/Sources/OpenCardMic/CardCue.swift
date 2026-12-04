import Foundation

/// A short signal the app asks the card to give with its own LED and vibration motor (firmware s7a and later, lock-capable
/// cards only). A cue is a name for "what happened"; `CardCue.steps` maps it to B1/B2 frames, so a firmware that learns
/// more patterns only changes this mapping.
enum CardCue: Equatable {
    case pairingSucceeded
    case recordingStopped
    case syncFinished
    case updateSucceeded
    case updateFailed
    /// "Find device": ten seconds of yellow flashes and two short buzzes.
    case find
    case cancelFind
    case syncProgress
    case syncProgressEnd

    static let opVibrate: UInt8 = 0xB1
    static let opLed: UInt8 = 0xB2

    enum Colour: UInt8 { case red = 0, green, blue, yellow, white, magenta }
    enum LedMode: UInt8 { case solid = 0, blink400, blink200, flash2s, doubleFlash2s }
    enum Buzz: UInt8 { case cancel = 0, long = 1, twoShort = 2, custom = 3, threeShort = 4 }

    /// One frame sent to the card; B2 frames need the LED capability bit, B1 frames the vibrate bit.
    struct Step: Equatable {
        let frame: [UInt8]
        var isLed: Bool { return frame.first == CardCue.opLed }
    }

    static func led(_ colour: Colour, _ mode: LedMode, ticks: UInt8) -> Step {
        return Step(frame: [opLed, colour.rawValue, mode.rawValue, ticks])
    }

    static func ledRelease() -> Step {
        return Step(frame: [opLed, Colour.white.rawValue, LedMode.solid.rawValue, 0])
    }

    static func buzz(_ b: Buzz, ms: UInt16? = nil) -> Step {
        if b == .custom, let ms = ms { return Step(frame: [opVibrate, b.rawValue, UInt8(ms >> 8), UInt8(ms & 0xFF)]) }
        return Step(frame: [opVibrate, b.rawValue])
    }

    /// The frames of the cue in sending order (LED first, then vibration), for what the card reports it can do.
    func steps(caps: DeviceCaps) -> [Step] {
        switch self {
        case .pairingSucceeded:
            return [CardCue.led(.green, .solid, ticks: 3), CardCue.buzz(.twoShort)]
        case .recordingStopped:
            return [CardCue.led(.blue, .blink200, ticks: 4)]
        case .syncFinished:
            return [CardCue.led(.white, .blink200, ticks: 6)]
        case .updateSucceeded:
            return [CardCue.led(.green, .blink200, ticks: 6), CardCue.buzz(.twoShort)]
        case .updateFailed:
            if caps.cueAutonomous { return [] }
            return [CardCue.led(.red, .blink200, ticks: 6), CardCue.buzz(caps.cueThreeBuzz ? .threeShort : .long)]
        case .find:
            return [CardCue.led(.yellow, .blink200, ticks: 50), CardCue.buzz(caps.cueThreeBuzz ? .threeShort : .twoShort)]
        case .cancelFind:
            return [CardCue.ledRelease(), CardCue.buzz(.cancel)]
        case .syncProgress:
            return caps.cueSlowModes ? [CardCue.led(.blue, .flash2s, ticks: 150)] : []
        case .syncProgressEnd:
            return caps.cueSlowModes ? [CardCue.ledRelease()] : []
        }
    }

    var name: String {
        switch self {
        case .pairingSucceeded: return "pairing succeeded"
        case .recordingStopped: return "recording stopped"
        case .syncFinished: return "sync finished"
        case .updateSucceeded: return "update succeeded"
        case .updateFailed: return "update failed"
        case .find: return "find"
        case .cancelFind: return "cancel find"
        case .syncProgress: return "sync in progress"
        case .syncProgressEnd: return "sync progress end"
        }
    }
}

/// Whether and what to send. Pure so it can be tested without a card.
enum CardCuePolicy {
    /// The frames to send now, possibly none. Nothing goes to a stock or unknown card, a link that is not open and
    /// unlocked, or a card whose B3 reply lacks the matching bit. While the card records the LED is never touched
    /// (the stock blue light stays); vibration still goes out.
    static func frames(_ cue: CardCue, knowledge: LockKnowledge, linkOpen: Bool, caps: DeviceCaps?, recording: Bool) -> [[UInt8]] {
        guard linkOpen, knowledge == .lockCapable, let caps = caps else { return [] }
        var out: [[UInt8]] = []
        for step in cue.steps(caps: caps) {
            if step.isLed {
                if recording || !caps.led { continue }
            } else if !caps.vibrate {
                continue
            }
            if CardCueFrameCheck.isValid(step.frame, cueMask: caps.cues) { out.append(step.frame) }
        }
        return out
    }

    /// "Find device" is offered on an open, unlocked, lock-capable link whose card has an LED (or a motor: while it records
    /// the buzz alone still works).
    static func findAvailable(knowledge: LockKnowledge, linkOpen: Bool, caps: DeviceCaps?, recording: Bool) -> Bool {
        return !frames(.find, knowledge: knowledge, linkOpen: linkOpen, caps: caps, recording: recording).isEmpty
            && (caps?.led == true)
    }

    /// The "sync finished" flash follows a sync that fetched something, or any sync the user started.
    static func syncCueWanted(downloaded: Int, userInitiated: Bool) -> Bool {
        return downloaded >= 1 || userInitiated
    }

    /// The download keeps the "sync in progress" light alive: at most every 25 s (the cue lasts 30 s).
    static let progressRefresh: TimeInterval = 25

    static func shouldRefreshProgress(lastSent: Date?, now: Date) -> Bool {
        guard let last = lastSent else { return true }
        return now < last || now.timeIntervalSince(last) >= progressRefresh
    }

    /// How long a cue waits for the card's reply, per frame. A cue never holds anything up for longer.
    static let replyTimeout: Double = 0.7
    /// A cue queued for the next unlock is dropped when it is older than this.
    static let queuedLifetime: TimeInterval = 30
}

/// What the card answered to B1 / B2 (payload without the opcode).
enum CardCueReply: Equatable {
    case started
    case badArguments
    case busy
    case refused
    case none
    case unknown(UInt8)

    /// B1 reply `id status`: 01 started, 00 bad args, 02 busy or rate limited, 03 refused.
    static func parseVibrate(_ payload: [UInt8]?) -> CardCueReply {
        guard let p = payload, p.count >= 2 else { return .none }
        switch p[1] {
        case 0x01: return .started
        case 0x00: return .badArguments
        case 0x02: return .busy
        case 0x03: return .refused
        default: return .unknown(p[1])
        }
    }

    /// B2 reply `status`: 01 ok, 00 bad args, 02 refused (the pairing window is open).
    static func parseLed(_ payload: [UInt8]?) -> CardCueReply {
        guard let p = payload, p.count >= 1 else { return .none }
        switch p[0] {
        case 0x01: return .started
        case 0x00: return .badArguments
        case 0x02: return .refused
        default: return .unknown(p[0])
        }
    }

    static func parse(op: UInt8, payload: [UInt8]?) -> CardCueReply {
        return op == CardCue.opLed ? parseLed(payload) : parseVibrate(payload)
    }

    var text: String {
        switch self {
        case .started: return "ok"
        case .badArguments: return "bad arguments"
        case .busy: return "busy"
        case .refused: return "refused"
        case .none: return "no reply"
        case .unknown(let s): return "status \(s)"
        }
    }
}

/// Allowlist check for the B1/B2 frames `CardProtocol.validate` lets through.
enum CardCueFrameCheck {
    static func isValid(_ frame: [UInt8], cueMask: UInt8 = 0) -> Bool {
        guard let op = frame.first else { return false }
        let p = Array(frame.dropFirst())
        switch op {
        case CardCue.opVibrate:
            let maxId = cueMask & 0x02 != 0 ? CardCue.Buzz.threeShort.rawValue : CardCue.Buzz.custom.rawValue
            guard let id = p.first, id <= maxId else { return false }
            if id == CardCue.Buzz.custom.rawValue {
                guard p.count == 3 else { return false }
                let ms = Int(p[1]) << 8 | Int(p[2])
                return (200...800).contains(ms)
            }
            return p.count == 1
        case CardCue.opLed:
            guard p.count == 3 else { return false }
            let maxMode = cueMask & 0x01 != 0 ? CardCue.LedMode.doubleFlash2s.rawValue : CardCue.LedMode.blink200.rawValue
            return p[0] <= CardCue.Colour.magenta.rawValue && p[1] <= maxMode && p[2] <= 150
        default:
            return false
        }
    }
}

/// The phone's own haptics: foreground only, only when the setting is on, never replayed.
enum AppHaptic: Equatable {
    case tick
    case success
    case error
}

enum AppHaptics {
    /// Emission-time gate: the app must be in the foreground now and the setting on.
    static func shouldEmit(enabled: Bool, phase: AppPhase) -> Bool {
        return enabled && phase == .active
    }

    /// A pairing press was detected: the count went up since the last report of this attempt.
    static func pressIncreased(previous: Int?, now: Int) -> Bool {
        return now > (previous ?? 0)
    }
}
