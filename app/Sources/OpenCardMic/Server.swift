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
    case unsafeURL

    var errorDescription: String? {
        switch self {
        case .unsafeURL: return "The server address can't include a username, password, query or fragment"
        case .notSetupURI: return "This isn't an OpenCardMic setup QR code"
        case .invalidURL: return "Invalid server address"
        case .missingToken: return "Missing access key"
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
        if c.user != nil || c.password != nil || c.query != nil || c.fragment != nil || normalized.contains("?") || normalized.contains("#") {
            return .failure(.unsafeURL)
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

enum ServerEndpoint {
    /// Builds `<base>/<segments…>?query` structurally; segments are percent-encoded, never concatenated raw.
    static func url(base: String, segments: [String], query: [(String, String)] = []) -> URL? {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var c = URLComponents(string: trimmed) else { return nil }
        var path = c.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        for s in segments {
            guard let e = s.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
            path += "/" + e
        }
        c.percentEncodedPath = path
        c.queryItems = query.isEmpty ? nil : query.map { URLQueryItem(name: $0.0, value: $0.1) }
        return c.url
    }
}

/// A setup request that has been parsed but not applied: nothing is saved or uploaded until the user confirms.
struct ProposedSetup: Identifiable, Equatable {
    enum Source: Equatable { case link, qr }
    let id = UUID()
    let config: ServerConfig
    let source: Source
    let replacingHost: String?

    var host: String { return URLComponents(string: config.url)?.host ?? config.url }
}
