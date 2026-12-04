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

extension CardDiagPages {
    /// Page 3 (firmware s9w): the OTA state machine. Frame bytes 3...12; page 4 and up answer `ff`.
    static let otaPage: UInt8 = 3

    struct Ota: Equatable {
        var gen: UInt8
        var fgen: UInt8
        var req: UInt8
        var done: UInt8
        var last: UInt8
        var e6: UInt8
        var att: UInt8
        var applyCommitted: Bool
        var phase: UInt8
        var fileOpen: Bool
    }

    /// Payload without the opcode: `ver page gen fgen req done last e6 att applyCommitted phase fileOpen ...`.
    static func parseOta(_ payload: [UInt8]?) -> Ota? {
        guard let p = payload, p.count >= 12, p[1] == otaPage else { return nil }
        return Ota(gen: p[2], fgen: p[3], req: p[4], done: p[5], last: p[6], e6: p[7], att: p[8],
                   applyCommitted: p[9] != 0, phase: p[10], fileOpen: p[11] != 0)
    }

    static func otaLine(_ o: Ota, reason: String) -> String {
        return "B8 p3 (\(reason)): gen=\(o.gen) fgen=\(o.fgen) req=\(o.req) done=\(o.done) last=\(o.last) e6=\(o.e6) att=\(o.att) "
            + "applyCommitted=\(o.applyCommitted ? "yes" : "no") phase=\(o.phase) (\(otaPhaseName(o.phase))) "
            + "fileOpen=\(o.fileOpen ? "yes" : "no")"
    }
}
