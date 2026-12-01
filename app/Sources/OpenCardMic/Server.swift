import Foundation

struct ServerConfig: Equatable {
    var url: String
    var token: String
    var name: String
}

enum ServerStatus: Equatable {
    case notConfigured
    case checking
    case ok(String)
    case unreachable
    case unauthorized

    var isOK: Bool {
        if case .ok = self { return true }
        return false
    }
}

enum SetupURIError: Error, Equatable, LocalizedError {
    case notSetupURI
    case invalidURL
    case missingToken

    var errorDescription: String? {
        switch self {
        case .notSetupURI: return "Това не е QR код за настройка на OpenCardMic"
        case .invalidURL: return "Невалиден адрес на сървъра"
        case .missingToken: return "Липсва ключ за достъп"
        }
    }
}

enum SetupURI {
    /// `opencardmic://setup?url=<urlencoded>&token=<token>&name=<urlencoded>`
    static func parse(_ text: String) -> Result<ServerConfig, SetupURIError> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "opencardmic",
              comps.host?.lowercased() == "setup" else {
            return .failure(.notSetupURI)
        }
        var url = ""
        var token = ""
        var name = ""
        for item in comps.queryItems ?? [] {
            switch item.name {
            case "url": url = item.value ?? ""
            case "token": token = item.value ?? ""
            case "name": name = item.value ?? ""
            default: break
            }
        }
        return makeConfig(url: url, token: token, name: name)
    }

    static func makeConfig(url: String, token: String, name: String) -> Result<ServerConfig, SetupURIError> {
        var normalized = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let c = URLComponents(string: normalized),
              let scheme = c.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = c.host, !host.isEmpty else {
            return .failure(.invalidURL)
        }
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanToken.isEmpty {
            return .failure(.missingToken)
        }
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return .success(ServerConfig(url: normalized, token: cleanToken, name: cleanName.isEmpty ? host : cleanName))
    }
}
