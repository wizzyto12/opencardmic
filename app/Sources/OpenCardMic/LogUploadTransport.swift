import Foundation

/// The real upload: gzip body to POST /v1/phone/logs with the phone token. Never follows a redirect off the server.
enum LogUploadTransport {
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()
    private static let originGuard = OriginGuard()

    private static var installID: String {
        let d = UserDefaults.standard
        if let id = d.string(forKey: LogShipping.installKey) { return id }
        let id = UUID().uuidString
        d.set(id, forKey: LogShipping.installKey)
        return id
    }

    private static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    static func send(text: String, cfg: ServerConfig, serials: [String]) async throws {
        guard let url = ServerEndpoint.url(base: cfg.url, segments: ["v1", "phone", "logs"]) else {
            throw SyncFailure("Invalid server address")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        for (k, v) in LogShipping.headers(install: installID, appVersion: appVersion, serials: serials, token: cfg.token) {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let (_, resp) = try await session.upload(for: req, from: Gzip.compress(text), delegate: originGuard)
        guard let http = resp as? HTTPURLResponse else { throw SyncFailure("No HTTP response") }
        guard http.statusCode == 200 else { throw SyncFailure("Server answered \(http.statusCode)") }
    }
}
