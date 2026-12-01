import Foundation

struct CleanupSettings: Equatable {
    var enabled = false
    var requireConsumer = true
}

struct RecordingStatus: Equatable {
    let name: String
    let asrSize: Int
    let asrSHA256: String
    let oggReady: Bool
    let downloaded: Int
    let processed: Int
}

enum StatusResult: Equatable {
    case found(RecordingStatus)
    case notFound
    case badRequest
    case unauthorized
    case forbidden
    case serverError(Int)
    case other(Int)
    case malformed
}

enum DigestHeader {
    static let name = "X-Content-SHA256"

    static func isValidHex(_ s: String) -> Bool {
        let u = Array(s.utf8)
        return u.count == 64 && u.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) || ($0 >= 0x41 && $0 <= 0x46) }
    }

    /// Lower-case hex for the header, or nil when the digest isn't a valid SHA-256.
    static func value(_ sha: String) -> String? {
        return isValidHex(sha) ? sha.lowercased() : nil
    }
}

enum StatusParser {
    /// `GET /v1/recordings/<name>/status` response → result. Every field is validated.
    static func parse(status: Int, body: Data, name: String) -> StatusResult {
        switch status {
        case 200:
            guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
                  let n = obj["name"] as? String, n == name,
                  let asr = obj["asr"] as? [String: Any],
                  let size = asr["size"] as? Int, size >= 0,
                  let sha = asr["sha256"] as? String, DigestHeader.isValidHex(sha),
                  let ogg = obj["ogg_ready"] as? Bool,
                  let consumers = obj["consumers"] as? [String: Any],
                  let dl = consumers["downloaded"] as? Int, dl >= 0,
                  let pr = consumers["processed"] as? Int, pr >= 0 else { return .malformed }
            return .found(RecordingStatus(name: n, asrSize: size, asrSHA256: sha.lowercased(),
                                          oggReady: ogg, downloaded: dl, processed: pr))
        case 404: return .notFound
        case 400: return .badRequest
        case 401: return .unauthorized
        case 403: return .forbidden
        case 500...599: return .serverError(status)
        default: return .other(status)
        }
    }
}

struct CleanupReceipt: Equatable {
    let serial: String
    let name: String
    let size: Int
    let sha256: String?
}

enum CleanupReason: String, Equatable {
    case disabled, released, stopping, deviceNotIdle, currentlyRecording
    case invalidName, noReceiptSha, serialMismatch, notListed, deviceSizeMismatch
    case serverNotFound, statusUnavailable, statusMismatch
    case serverSizeMismatch, serverShaMismatch, oggNotReady, consumerMissing

    /// Ambiguity or failure: the whole batch stops. Otherwise only this file is left for a later sync.
    var abortsBatch: Bool {
        switch self {
        case .disabled, .released, .stopping, .deviceNotIdle, .currentlyRecording, .serialMismatch,
             .deviceSizeMismatch, .statusUnavailable, .statusMismatch, .serverSizeMismatch, .serverShaMismatch:
            return true
        case .invalidName, .noReceiptSha, .notListed, .serverNotFound, .oggNotReady, .consumerMissing:
            return false
        }
    }
}

enum CleanupDecision: Equatable {
    case eligible
    case blocked(CleanupReason)
}

struct CleanupInput {
    var settings: CleanupSettings
    var released: Bool
    var stopping: Bool
    var connectedSerial: String
    var deviceState: RecordState?
    var recordingFilename: String?
    var receipt: CleanupReceipt?
    var listedSize: Int?
    var listed: Bool
    var status: StatusResult
}

enum CleanupPolicy {
    /// All conditions of docs/device-cleanup-spec.md, in a fixed order; the first failing one is returned.
    static func evaluate(name: String, _ i: CleanupInput) -> CleanupDecision {
        if !i.settings.enabled { return .blocked(.disabled) }
        if i.released { return .blocked(.released) }
        if i.stopping { return .blocked(.stopping) }
        if !RecordingFilename.isValid(name) { return .blocked(.invalidName) }
        guard let state = i.deviceState, state.isIdle else { return .blocked(.deviceNotIdle) }
        if i.recordingFilename == name { return .blocked(.currentlyRecording) }
        guard let r = i.receipt, r.name == name, let sha = r.sha256, DigestHeader.isValidHex(sha) else {
            return .blocked(.noReceiptSha)
        }
        if r.serial != i.connectedSerial { return .blocked(.serialMismatch) }
        if !i.listed { return .blocked(.notListed) }
        guard let listedSize = i.listedSize, listedSize == r.size else { return .blocked(.deviceSizeMismatch) }
        switch i.status {
        case .found(let s):
            if s.name != name { return .blocked(.statusMismatch) }
            if s.asrSize != r.size { return .blocked(.serverSizeMismatch) }
            if s.asrSHA256 != sha.lowercased() { return .blocked(.serverShaMismatch) }
            if !s.oggReady { return .blocked(.oggNotReady) }
            if i.settings.requireConsumer && s.downloaded < 1 && s.processed < 1 { return .blocked(.consumerMissing) }
            return .eligible
        case .notFound:
            return .blocked(.serverNotFound)
        default:
            return .blocked(.statusUnavailable)
        }
    }
}
