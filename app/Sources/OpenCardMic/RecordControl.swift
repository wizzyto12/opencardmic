import Foundation

enum RecordState: Equatable {
    case idle
    case recording
    case paused
    case unknown(Int)

    init(code: Int) {
        switch code {
        case 0: self = .idle
        case 1: self = .recording
        case 2: self = .paused
        default: self = .unknown(code)
        }
    }

    var isIdle: Bool { return self == .idle }
}

struct RecordStateReport: Equatable {
    let state: RecordState
    let durationS: Int?
    let filename: String?
}

struct StartRecordReply: Equatable {
    let ok: Bool
    let state: RecordState?
    let filename: String?
}

struct StopRecordReply: Equatable {
    let ok: Bool
    let durationS: Int?
    let filename: String?
}

/// The safety limit is enforced by the app, not the device: the firmware ignores the payload of opcode 01 and
/// stops by itself only at its hard-coded cap of 18000 s (5 h). The picker therefore stops at that cap.
enum RecordingLimit {
    static let minHours = 1
    static let maxHours = 5
    static let defaultHours = 2
    static let deviceCapSeconds = 18_000

    static func clampHours(_ h: Int) -> Int {
        return min(maxHours, max(minHours, h))
    }

    static func seconds(hours: Int) -> Int {
        return clampHours(hours) * 3600
    }
}

/// Which feature is sending: opcodes 01/02 are allowed only for `.recording`, opcode 05 only for `.cleanup`, F6/E6 only for `.firmware`.
enum CommandScope: Equatable {
    case read
    case recording
    case cleanup
    case firmware
    case lock
}

extension CardProtocol {
    static let opStartRecord: UInt8 = 0x01
    static let opRecordControl: UInt8 = 0x02
    static let opDelete: UInt8 = 0x05

    /// `01 00 00`: the payload is decorative (the firmware only logs it), exactly as the vendor app sends it.
    static func encodeStartRecord() -> [UInt8] {
        return [opStartRecord, 0x00, 0x00]
    }

    static func encodeStopRecord() -> [UInt8] { return [opRecordControl, 0x00] }

    static func encodeDelete(name: String) throws -> [UInt8] {
        guard RecordingFilename.isValid(name) else {
            throw ForbiddenCommand("delete is limited to YYYYMMDD_HHMMSS.asr names")
        }
        let raw = Array(name.utf8)
        return [opDelete, UInt8(raw.count)] + raw
    }

    private static func asciiName(_ bytes: ArraySlice<UInt8>) -> String? {
        let printable = bytes.filter { $0 >= 0x20 && $0 < 0x7F }
        if printable.isEmpty { return nil }
        return String(decoding: printable, as: UTF8.self)
    }

    /// Op 00 payload (opcode removed): `[state][dur u16BE][filename…]`; only the state byte is required.
    static func parseRecordState(_ payload: [UInt8]) -> RecordStateReport? {
        guard let s = payload.first else { return nil }
        var dur: Int? = nil
        var name: String? = nil
        if payload.count >= 3 {
            dur = (Int(payload[1]) << 8) | Int(payload[2])
            if payload.count > 3 { name = asciiName(payload[3...]) }
        }
        return RecordStateReport(state: RecordState(code: Int(s)), durationS: dur, filename: name)
    }

    /// Op 01 reply: `[ok][state][filename…]`.
    static func parseStartReply(_ payload: [UInt8]) -> StartRecordReply? {
        guard let ok = payload.first else { return nil }
        let state: RecordState? = payload.count >= 2 ? RecordState(code: Int(payload[1])) : nil
        let name: String? = payload.count > 2 ? asciiName(payload[2...]) : nil
        return StartRecordReply(ok: ok == 1, state: state, filename: name)
    }

    /// Op 02 reply: `[ctrl][ok]`, plus `[dur u16BE][filename]` after a stop.
    static func parseStopReply(_ payload: [UInt8]) -> StopRecordReply? {
        guard payload.count >= 2 else { return nil }
        var dur: Int? = nil
        var name: String? = nil
        if payload.count >= 4 {
            dur = (Int(payload[2]) << 8) | Int(payload[3])
            if payload.count > 4 { name = asciiName(payload[4...]) }
        }
        return StopRecordReply(ok: payload[1] == 1, durationS: dur, filename: name)
    }

    /// An opcode-01 frame with no start pending: the device announces that it stopped recording
    /// (`01 01 <state> <filename>`, sent at its 5 h cap).
    static func parseRecordingStoppedNotice(_ payload: [UInt8]) -> StartRecordReply? {
        guard let r = parseStartReply(payload), r.ok else { return nil }
        return r
    }

    /// Op 05 reply: `[1]` means deleted. Anything else is a failure.
    static func parseDeleteReply(_ payload: [UInt8]) -> Bool {
        return payload.first == 1
    }
}

/// Which request/response pairs have a request in flight. A reply for one is that request's reply, whatever the order of
/// the write acknowledgement and the notification.
struct RequestTracker {
    private var counts: [UInt8: Int] = [:]

    mutating func begin(_ op: UInt8) { counts[op, default: 0] += 1 }
    mutating func end(_ op: UInt8) {
        guard let n = counts[op] else { return }
        counts[op] = n > 1 ? n - 1 : nil
    }
    func isInFlight(_ op: UInt8) -> Bool { return (counts[op] ?? 0) > 0 }
}

enum RecordFrameClassifier {
    enum Kind: Equatable {
        /// The reply to our own start.
        case reply
        /// The card announcing that it stopped recording by itself.
        case deviceNotice
    }

    /// An inbound `01` is a device-stop notice only when no start of ours is in flight or waiting.
    static func classify(inFlight: Bool, waiterPending: Bool) -> Kind {
        return inFlight || waiterPending ? .reply : .deviceNotice
    }
}
