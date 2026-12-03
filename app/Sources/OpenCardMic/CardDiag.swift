import Foundation

/// B7: the card's heartbeat diagnostics (firmware s9o+, B3 caps bit 5). Authenticated only, no payload. The reply is
/// `b7 armed period flags2 workflags queue lastrel runsLo runsHi skipAliveLo skipAliveHi skipBusyLo skipBusyHi skipNfLo
/// skipNfHi seq aliveMask liveMask` (18 bytes; 16-bit counters little endian).
enum CardDiag {
    static let op: UInt8 = 0xB7
    static let payloadLength = 17

    struct Report: Equatable {
        var armed: Bool
        var period: UInt8
        var poison: Bool
        var authConnIsSlot: Bool
        var workFlags: UInt8
        var queue: UInt8
        var lastRelease: UInt8
        var runs: UInt16
        var skipAlive: UInt16
        var skipBusy: UInt16
        var skipNf: UInt16
        var seq: UInt8
        var aliveMask: UInt8
        var liveMask: UInt8
    }

    /// Payload without the opcode.
    static func parse(_ payload: [UInt8]?) -> Report? {
        guard let p = payload, p.count >= payloadLength else { return nil }
        func u16(_ i: Int) -> UInt16 { return UInt16(p[i]) | (UInt16(p[i + 1]) << 8) }
        return Report(armed: p[0] != 0, period: p[1], poison: p[2] & 0x01 != 0, authConnIsSlot: p[2] & 0x02 != 0,
                      workFlags: p[3], queue: p[4], lastRelease: p[5], runs: u16(6), skipAlive: u16(8), skipBusy: u16(10),
                      skipNf: u16(12), seq: p[14], aliveMask: p[15], liveMask: p[16])
    }

    /// Only a lock-capable card whose B3 reply has bit 5 is ever asked; stock and older firmware never see B7.
    static func mayRead(knowledge: LockKnowledge, caps: DeviceCaps?) -> Bool {
        return knowledge == .lockCapable && caps?.diagnostic == true
    }

    static func workName(_ flags: UInt8) -> String {
        var names: [String] = []
        if flags & 0x01 != 0 { names.append("running") }
        if flags & 0x02 != 0 { names.append("canceling") }
        if flags & 0x04 != 0 { names.append("queued") }
        if flags & 0x08 != 0 { names.append("delayed") }
        return names.isEmpty ? "idle" : names.joined(separator: "+")
    }

    static func queueName(_ q: UInt8) -> String {
        switch q {
        case 0: return "null"
        case 1: return "system"
        case 2: return "other"
        default: return "?\(q)"
        }
    }

    static func releaseName(_ r: UInt8) -> String {
        switch r {
        case 0: return "clean"
        case 1: return "reinit"
        case 0xFF: return "poisoned"
        default: return "?\(r)"
        }
    }

    static func maskName(_ m: UInt8) -> String {
        if m == 0 { return "alive" }
        let bits = ["not armed", "no period", "poisoned", "not authenticated", "not the vendor slot"]
        let names = bits.enumerated().filter { m & (1 << UInt8($0.offset)) != 0 }.map { $0.element }
        return names.isEmpty ? "0x\(hex(m))" : names.joined(separator: ", ")
    }

    private static func hex(_ b: UInt8) -> String { return String(format: "%02X", Int(b)) }

    /// One line, named fields.
    static func line(_ r: Report, reason: String) -> String {
        return "B7 (\(reason)): armed=\(r.armed ? "yes" : "no") period=\(r.period) s poison=\(r.poison ? "yes" : "no") "
            + "slot=\(r.authConnIsSlot ? "yes" : "no") work=0x\(hex(r.workFlags)) (\(workName(r.workFlags))) "
            + "queue=\(queueName(r.queue)) lastRelease=\(releaseName(r.lastRelease)) runs=\(r.runs) "
            + "skipAlive=\(r.skipAlive) skipBusy=\(r.skipBusy) skipNf=\(r.skipNf) seq=\(r.seq) "
            + "aliveMask=0x\(hex(r.aliveMask)) (\(maskName(r.aliveMask))) liveMask=0x\(hex(r.liveMask)) (\(maskName(r.liveMask)))"
    }
}

/// The observer snapshot is logged only for a heartbeat wake or while a call exists, and at most once per interval.
enum SnapshotLogPolicy {
    static let interval: TimeInterval = 10

    static func shouldLog(heartbeat: Bool, callsEmpty: Bool, last: Date?, now: Date) -> Bool {
        guard heartbeat || !callsEmpty else { return false }
        return due(last: last, now: now)
    }

    /// The cheap check that runs before the (expensive) CallKit snapshot is taken.
    static func due(last: Date?, now: Date) -> Bool {
        guard let last = last else { return true }
        return now < last || now.timeIntervalSince(last) >= interval
    }
}
