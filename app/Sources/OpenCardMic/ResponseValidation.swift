import Foundation

enum UploadResult: Equatable {
    case stored
    case exists
    case conflict
    case unauthorized
    case forbidden
    case tooLarge
    case serverError(Int)
    case failed(Int)
    case malformed
    case digestMismatch
}

enum ServerError: Error, LocalizedError {
    case unauthorized

    var errorDescription: String? {
        return "Wrong server key"
    }
}

enum ServerHealth: Equatable {
    case ok(serverID: String?)
    case unauthorized
    case unreachable
}

/// Decides what a server response means. A 2xx status alone is never enough to delete a local file:
/// the JSON acknowledgement must say so.
enum ResponseValidator {
    private static func object(_ body: Data) -> [String: Any]? {
        return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }

    static func upload(status: Int, body: Data) -> UploadResult {
        switch status {
        case 200:
            return object(body)?["status"] as? String == "exists" ? .exists : .malformed
        case 201:
            return object(body)?["status"] as? String == "stored" ? .stored : .malformed
        case 400:
            return object(body)?["error"] as? String == "digest_mismatch" ? .digestMismatch : .failed(400)
        case 401: return .unauthorized
        case 403: return .forbidden
        case 409: return .conflict
        case 413: return .tooLarge
        case 500...599: return .serverError(status)
        default: return .failed(status)
        }
    }

    static func ping(status: Int, body: Data) -> Bool {
        guard status == 200, let obj = object(body),
              obj["ok"] as? Bool == true,
              obj["app"] as? String == "opencardmic",
              let api = obj["api"] as? Int, api >= 1 else { return false }
        return true
    }

    static func health(status: Int, body: Data) -> ServerHealth {
        switch status {
        case 200:
            guard let obj = object(body), obj["ok"] as? Bool == true,
                  let api = obj["api"] as? Int, api >= 1 else { return .unreachable }
            let id = obj["server_id"] as? String
            return .ok(serverID: (id?.isEmpty == false) ? id : nil)
        case 401:
            return .unauthorized
        default:
            return .unreachable
        }
    }

    /// Names the server reports missing, limited to names that were actually asked about.
    static func missing(status: Int, body: Data, requested: [String]) throws -> [String] {
        if status == 401 { throw ServerError.unauthorized }
        guard status == 200 else { throw SyncFailure("/v1/missing returned HTTP \(status)") }
        guard let obj = object(body), let names = obj["missing"] as? [String] else {
            throw SyncFailure("/v1/missing: invalid JSON")
        }
        let asked = Set(requested)
        return names.filter { asked.contains($0) }
    }

    static func message(for result: UploadResult) -> String? {
        switch result {
        case .conflict: return "A different recording with this name is already on the server (409)"
        case .forbidden: return "The server key can't upload (403)"
        case .tooLarge: return "Too large for the server (413)"
        case .serverError(let code): return "Server error (HTTP \(code)); will retry"
        case .failed(let code): return "HTTP \(code)"
        case .malformed: return "Unexpected response from the server"
        case .digestMismatch: return "The server received different bytes (digest mismatch); will retry"
        default: return nil
        }
    }
}

enum RedirectPolicy {
    /// Same host and port; the scheme may stay or upgrade from http to https. Anything else is an error.
    static func allows(from: URL, to: URL) -> Bool {
        guard let fh = from.host?.lowercased(), let th = to.host?.lowercased(), fh == th else { return false }
        let fs = from.scheme?.lowercased()
        let ts = to.scheme?.lowercased()
        let okScheme = fs == ts || (fs == "http" && ts == "https")
        if !okScheme { return false }
        if fs == ts { return from.port == to.port }
        let fromPort = from.port ?? 80
        let toPort = to.port ?? 443
        return fromPort == 80 ? toPort == 443 : fromPort == toPort
    }
}
