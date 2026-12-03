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

/// B8 (firmware s9p+, B3 caps bit 7): three 20-byte diagnostic pages, authenticated, `B8 [page]`. Replies are
/// `b8 ver page ...`; an unknown page answers `b8 ver page ff`. The payload below has the opcode removed, so field `n`
/// of the card's frame is `payload[n - 1]`. Multi-byte fields are little endian.
enum CardDiagPages {
    static let op: UInt8 = 0xB8
    static let pages: ClosedRange<UInt8> = 0...2

    static func encode(page: UInt8) -> [UInt8] { return [op, page] }

    /// Page 0: uptime, clocks and the state flags.
    struct Clock: Equatable {
        var flags: UInt8
        /// Kernel uptime in ms. It does not advance while the card sleeps.
        var uptimeMs: UInt32
        /// 32 MHz sleep-compensated counter (wraps every 134 s).
        var compensatedTicks: UInt32
        /// PMU 8 Hz counter (125 ms units), counts through sleep.
        var pmu8Hz: UInt32
        var wakeLockPartial: UInt8
        var wakeLockFull: UInt8

        var armed: Bool { return flags & 0x01 != 0 }
        var timerRunning: Bool { return flags & 0x02 != 0 }
        /// Legacy kernel-work mode; clear means T1.
        var legacyMode: Bool { return flags & 0x04 != 0 }
        var otaBlocksB4: Bool { return flags & 0x08 != 0 }
        var fault: Bool { return flags & 0x10 != 0 }
        var alive: Bool { return flags & 0x20 != 0 }
    }

    /// Page 1: why the heartbeat stopped and the T1 counters.
    struct Counters: Equatable {
        var stopReason: UInt8
        var arm: UInt16
        var fire: UInt16
        var submit: UInt16
        var worker: UInt16
        var send: UInt16
        var rearmFail: UInt16
        var isrSkip: UInt16
        var stale: UInt16
    }

    /// Page 2: fault and OTA state.
    struct Status: Equatable {
        var lastError: UInt8
        var otaPending: Bool
        var otaFileOpen: Bool
        var fault: UInt8
        var stopFail: UInt8
        var otaPhase: UInt8
        var isrFail: UInt16
        var flags: UInt8
        var generation: UInt8
    }

    enum Page: Equatable {
        case clock(Clock)
        case counters(Counters)
        case status(Status)
        /// The card doesn't know this page (`b8 ver page ff`).
        case unknown(page: UInt8)
    }

    private static func u16(_ p: [UInt8], _ i: Int) -> UInt16 { return UInt16(p[i]) | (UInt16(p[i + 1]) << 8) }
    private static func u32(_ p: [UInt8], _ i: Int) -> UInt32 {
        return UInt32(p[i]) | (UInt32(p[i + 1]) << 8) | (UInt32(p[i + 2]) << 16) | (UInt32(p[i + 3]) << 24)
    }

    /// Payload without the opcode, 19 bytes for a page, 3 for an unknown page.
    static func parse(_ payload: [UInt8]?) -> Page? {
        guard let p = payload, p.count >= 3 else { return nil }
        let page = p[1]
        if p.count == 3 && p[2] == 0xFF { return .unknown(page: page) }
        guard p.count >= 19 else { return nil }
        switch page {
        case 0:
            return .clock(Clock(flags: p[2], uptimeMs: u32(p, 3), compensatedTicks: u32(p, 7), pmu8Hz: u32(p, 11),
                                wakeLockPartial: p[17], wakeLockFull: p[18]))
        case 1:
            return .counters(Counters(stopReason: p[2], arm: u16(p, 3), fire: u16(p, 5), submit: u16(p, 7), worker: u16(p, 9),
                                      send: u16(p, 11), rearmFail: u16(p, 13), isrSkip: u16(p, 15), stale: u16(p, 17)))
        case 2:
            return .status(Status(lastError: p[2], otaPending: p[3] != 0, otaFileOpen: p[4] != 0, fault: p[5], stopFail: p[6],
                                  otaPhase: p[14], isrFail: u16(p, 15), flags: p[17], generation: p[18]))
        default:
            return .unknown(page: page)
        }
    }

    /// Only a lock-capable card whose B3 reply has bit 7 is ever asked.
    static func mayRead(knowledge: LockKnowledge, caps: DeviceCaps?) -> Bool {
        return knowledge == .lockCapable && caps?.pageDiagnostic == true
    }

    static func stopReasonName(_ r: UInt8) -> String {
        switch r {
        case 0: return "none"
        case 1: return "worker not alive"
        case 2: return "re-arm failed"
        case 3: return "command"
        case 4: return "update"
        case 5: return "T1 callback found unusable state"
        case 6: return "T1 submit failed"
        case 7: return "T1 callback found the work busy"
        default: return "?\(r)"
        }
    }

    static func otaPhaseName(_ p: UInt8) -> String {
        switch p {
        case 0: return "none"
        case 1: return "staging"
        case 2: return "final"
        default: return "?\(p)"
        }
    }

    /// One line per page, named fields.
    static func line(_ page: Page, reason: String) -> String {
        switch page {
        case .clock(let c):
            return "B8 p0 (\(reason)): uptime=\(c.uptimeMs) ms compensated=\(c.compensatedTicks) pmu8Hz=\(c.pmu8Hz) "
                + "armed=\(c.armed ? "yes" : "no") timer=\(c.timerRunning ? "yes" : "no") mode=\(c.legacyMode ? "legacy" : "T1") "
                + "otaBlocksB4=\(c.otaBlocksB4 ? "yes" : "no") fault=\(c.fault ? "yes" : "no") alive=\(c.alive ? "yes" : "no") "
                + "wakeLocks=\(c.wakeLockPartial)/\(c.wakeLockFull)"
        case .counters(let k):
            return "B8 p1 (\(reason)): stop=\(k.stopReason) (\(stopReasonName(k.stopReason))) arm=\(k.arm) fire=\(k.fire) "
                + "submit=\(k.submit) worker=\(k.worker) send=\(k.send) rearmFail=\(k.rearmFail) isrSkip=\(k.isrSkip) stale=\(k.stale)"
        case .status(let s):
            return "B8 p2 (\(reason)): lastErr=\(s.lastError) fault=\(s.fault) otaPending=\(s.otaPending ? "yes" : "no") "
                + "otaFile=\(s.otaFileOpen ? "yes" : "no") otaPhase=\(s.otaPhase) (\(otaPhaseName(s.otaPhase))) "
                + "isrFail=\(s.isrFail) stopFail=\(s.stopFail) flags=0x\(String(format: "%02X", Int(s.flags))) gen=\(s.generation)"
        case .unknown(let n):
            return "B8 p\(n) (\(reason)): the card doesn't know this page"
        }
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
