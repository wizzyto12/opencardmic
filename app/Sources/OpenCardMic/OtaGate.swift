import Foundation

extension DeviceCaps {
    /// B3 cue byte bit 3 (firmware s9w and later): E6 is gated (`e6 <sel> 00` = refused) and the card releases a finished
    /// transfer. Everything in this file applies only to a card that reports it.
    var otaGate: Bool { return cues & 0x08 != 0 }
}

/// What came back after E6 on a card with the gate.
enum OtaTriggerOutcome: Equatable {
    /// No refusal: the card restarts to apply the package and drops the link.
    case applying
    /// `e6 <sel> 00`: nothing was applied and the link is still up.
    case refused
}

enum OtaTriggerReply {
    /// Reply payload (opcode removed): `<sel> 00` is the refusal. Silence or anything else is no refusal.
    static func isRefusal(payload: [UInt8]?, selector: UInt8) -> Bool {
        guard let p = payload, p.count >= 2 else { return false }
        return p[0] == selector && p[1] == 0x00
    }

    /// How long to listen for a refusal before waiting for the link to drop.
    static let refusalWindow: Double = 1.5
}

/// The install-lifecycle marker around E6. `.restarting` is saved before E6 so that an app kill during a real apply
/// still resolves to "verifying"; a terminal refusal means nothing was applied, so the marker goes back to `.installing`
/// (a clean, retryable failure) instead of staying `.restarting`.
enum OtaLifecycle {
    static func marker(after outcome: OtaTriggerOutcome, partIndex: Int) -> (phase: FirmwarePhase, doneParts: Int) {
        switch outcome {
        case .applying: return (.restarting, partIndex + 1)
        case .refused: return (.installing, partIndex)
        }
    }
}

/// A refused E6 is never repeated. The part is transferred again (F6 01, data, F6 02, E6) once; a second refusal fails.
enum OtaRefusalPolicy {
    static let maxRedos = 1
    /// E6 may be refused in a window of a few ms right after F6 02: it is sent a second time after a short pause, and only
    /// a second refusal sends the part through the transfer again.
    static let triggerSends = 2
    static let resendPause: Double = 0.3
    static let failureText = "The update was not applied"

    enum Decision: Equatable { case redoTransfer, fail }

    static func decide(redosDone: Int) -> Decision {
        return redosDone < maxRedos ? .redoTransfer : .fail
    }
}

/// "A transfer was interrupted": set when the card accepts F6 01, cleared when the F6 02 reply arrives, after the cleanup
/// or after a successful update. Kept per card serial so it survives a relaunch.
struct OtaCleanupFlags {
    var defaults: UserDefaults = .standard

    static func key(serial: String) -> String { return "ota.cleanup.\(serial)" }

    func isSet(serial: String) -> Bool { return defaults.bool(forKey: OtaCleanupFlags.key(serial: serial)) }
    func set(serial: String) { defaults.set(true, forKey: OtaCleanupFlags.key(serial: serial)) }
    func clear(serial: String) { defaults.removeObject(forKey: OtaCleanupFlags.key(serial: serial)) }
}

enum OtaCleanupPolicy {
    /// The authenticated `F6 02` after an interrupted transfer: lock-capable card with the gate, flag set, once per link.
    static func shouldRunOnConnect(flagSet: Bool, knowledge: LockKnowledge, caps: DeviceCaps?, doneThisLink: Bool) -> Bool {
        return flagSet && !doneThisLink && knowledge == .lockCapable && caps?.otaGate == true
    }

    /// The flag is only kept while the card could still be holding an open transfer: on a card with the gate.
    static func shouldMarkTransfer(knowledge: LockKnowledge, caps: DeviceCaps?) -> Bool {
        return knowledge == .lockCapable && caps?.otaGate == true
    }
}

/// B4 refused with status 02 on a card with the gate: run the cleanup once per link and ask B4 once more.
struct B4CleanupRetry {
    var gate: Bool
    var cleanupAlreadyDone: Bool
    var apply: () async -> HeartbeatConfigurator.Outcome
    var cleanup: () async -> Void

    func run() async -> HeartbeatConfigurator.Outcome {
        let first = await apply()
        guard first == .otaPending, gate, !cleanupAlreadyDone else { return first }
        await cleanup()
        return await apply()
    }
}

/// `f6 00` on a prepare (firmware s9x): a finalize or apply is still in flight. Asked again after a pause, a few times.
enum OtaPrepareBusyPolicy {
    static let busyCode: UInt8 = 0x00
    static let maxRetries = 5
    static let pauseNanoseconds: UInt64 = 1_000_000_000

    static func shouldRetry(code: UInt8, retriesDone: Int) -> Bool {
        return code == busyCode && retriesDone < maxRetries
    }
}

extension CardDiagPages {
    /// Page 3 (firmware s9x): the OTA state machine. Frame bytes 3...14; page 4 and up answer `ff`.
    static let otaPage: UInt8 = 3

    struct Ota: Equatable {
        var gen: UInt8
        var target: UInt8
        var req: UInt8
        var done: UInt8
        /// 2 ok, 3 bad, 0 none.
        var verdict: UInt8
        var verdictGen: UInt8
        var verdictTarget: UInt8
        var e6Record: UInt8
        var attempt: UInt8
        var applyCommitted: Bool
        var phase: UInt8
        var fileOpen: Bool
    }

    /// Payload without the opcode: `ver page gen target req done verdict verdictGen verdictTarget e6 attempt applyCommitted
    /// phase fileOpen ...`. Longer replies are accepted; a shorter one is not.
    static func parseOta(_ payload: [UInt8]?) -> Ota? {
        guard let p = payload, p.count >= 14, p[1] == otaPage else { return nil }
        return Ota(gen: p[2], target: p[3], req: p[4], done: p[5], verdict: p[6], verdictGen: p[7], verdictTarget: p[8],
                   e6Record: p[9], attempt: p[10], applyCommitted: p[11] != 0, phase: p[12], fileOpen: p[13] != 0)
    }

    static func verdictName(_ v: UInt8) -> String {
        switch v {
        case 0: return "none"
        case 2: return "ok"
        case 3: return "bad"
        default: return "?\(v)"
        }
    }

    static func otaLine(_ o: Ota, reason: String) -> String {
        return "B8 p3 (\(reason)): gen=\(o.gen) target=\(o.target) req=\(o.req) done=\(o.done) "
            + "verdict=\(o.verdict) (\(verdictName(o.verdict))) verdictGen=\(o.verdictGen) verdictTarget=\(o.verdictTarget) "
            + "e6=\(o.e6Record) attempt=\(o.attempt) applyCommitted=\(o.applyCommitted ? "yes" : "no") "
            + "phase=\(o.phase) (\(otaPhaseName(o.phase))) fileOpen=\(o.fileOpen ? "yes" : "no")"
    }
}
