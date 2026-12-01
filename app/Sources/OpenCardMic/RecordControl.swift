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

enum RecordingLimit {
    static let minHours = 1
    static let maxHours = 18
    static let defaultHours = 2
    static let maxSeconds = 64_800

    static func clampHours(_ h: Int) -> Int {
        return min(maxHours, max(minHours, h))
    }

    static func seconds(hours: Int) -> Int {
        return clampHours(hours) * 3600
    }

    static func isValidSeconds(_ s: Int) -> Bool {
        return s >= 1 && s <= maxSeconds
    }
}

/// Which feature is sending: opcodes 01/02 are allowed only for `.recording`, opcode 05 only for `.cleanup`.
enum CommandScope: Equatable {
    case read
    case recording
    case cleanup
}

extension CardProtocol {
    static let opStartRecord: UInt8 = 0x01
    static let opRecordControl: UInt8 = 0x02
    static let opDelete: UInt8 = 0x05

    static func encodeStartRecord(timeoutSec: Int) throws -> [UInt8] {
        guard RecordingLimit.isValidSeconds(timeoutSec) else {
            throw ForbiddenCommand("record timeout must be 1...\(RecordingLimit.maxSeconds) s")
        }
        return [opStartRecord, UInt8((timeoutSec >> 8) & 0xFF), UInt8(timeoutSec & 0xFF)]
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

    /// Op 05 reply: `[1]` means deleted. Anything else is a failure.
    static func parseDeleteReply(_ payload: [UInt8]) -> Bool {
        return payload.first == 1
    }
}
