import Foundation

/// Refuses redirects that leave the configured origin, so credentials and audio never follow a hop elsewhere.
final class OriginGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        if let from = task.originalRequest?.url, let to = request.url, RedirectPolicy.allows(from: from, to: to) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}

struct Uploader {
    let base: String
    let token: String

    init(config: ServerConfig) {
        self.base = config.url
        self.token = config.token
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private static let originGuard = OriginGuard()

    private func makeURL(_ segments: [String], query: [(String, String)] = []) throws -> URL {
        guard let url = ServerEndpoint.url(base: base, segments: segments, query: query) else {
            throw SyncFailure("Invalid server address")
        }
        return url
    }

    private func authorize(_ req: inout URLRequest) {
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    private func status(_ resp: URLResponse) throws -> Int {
        guard let http = resp as? HTTPURLResponse else { throw SyncFailure("No HTTP response") }
        return http.statusCode
    }

    /// Throws only `CancellationError`; every other failure means "not reachable".
    func ping() async throws -> Bool {
        guard let url = try? makeURL(["v1", "ping"]) else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        do {
            let (data, resp) = try await Uploader.session.data(for: req, delegate: Uploader.originGuard)
            return ResponseValidator.ping(status: try status(resp), body: data)
        } catch {
            if isCancellationError(error) { throw CancellationError() }
            return false
        }
    }

    func health() async throws -> ServerHealth {
        guard let url = try? makeURL(["v1", "health"]) else { return .unreachable }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        authorize(&req)
        do {
            let (data, resp) = try await Uploader.session.data(for: req, delegate: Uploader.originGuard)
            return ResponseValidator.health(status: try status(resp), body: data)
        } catch {
            if isCancellationError(error) { throw CancellationError() }
            return .unreachable
        }
    }

    func missing(files: [(name: String, size: Int)]) async throws -> [String] {
        var req = URLRequest(url: try makeURL(["v1", "missing"]))
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authorize(&req)
        var list: [[String: Any]] = []
        for f in files {
            list.append(["name": f.name, "size": f.size])
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: ["files": list])
        do {
            let (data, resp) = try await Uploader.session.data(for: req, delegate: Uploader.originGuard)
            return try ResponseValidator.missing(status: try status(resp), body: data, requested: files.map { $0.name })
        } catch {
            if isCancellationError(error) { throw CancellationError() }
            throw error
        }
    }

    /// Cancelling the calling task cancels the request; that surfaces as `CancellationError`.
    func upload(fileURL: URL, name: String, size: Int, sha256: String,
                call: CallInfo? = nil) async throws -> UploadResult {
        guard let digest = DigestHeader.value(sha256) else { throw SyncFailure("Invalid digest") }
        var req = URLRequest(url: try makeURL(["v1", "recordings", name], query: [("size", String(size))]))
        req.httpMethod = "PUT"
        req.timeoutInterval = 120
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(digest, forHTTPHeaderField: DigestHeader.name)
        if let meta = call?.headerValue() { req.setValue(meta, forHTTPHeaderField: CallInfo.headerName) }
        authorize(&req)
        do {
            let (data, resp) = try await Uploader.session.upload(for: req, fromFile: fileURL, delegate: Uploader.originGuard)
            return ResponseValidator.upload(status: try status(resp), body: data)
        } catch {
            if isCancellationError(error) { throw CancellationError() }
            throw error
        }
    }

    func phoneRecordings(limit: Int, cursor: String?) async throws -> ServerListResult {
        var query = [("limit", String(limit))]
        if let cursor = cursor { query.append(("cursor", cursor)) }
        var req = URLRequest(url: try makeURL(["v1", "phone", "recordings"], query: query))
        req.timeoutInterval = 15
        authorize(&req)
        do {
            let (data, resp) = try await Uploader.session.data(for: req, delegate: Uploader.originGuard)
            return ServerListParser.parse(status: try status(resp), body: data)
        } catch {
            if isCancellationError(error) { throw CancellationError() }
            throw error
        }
    }

    /// `GET /v1/recordings/<name>/status`: what the server holds for this recording. Only the delete-after-backup
    /// check uses it; transport errors throw, cancellation surfaces as `CancellationError`.
    func status(name: String) async throws -> StatusResult {
        var req = URLRequest(url: try makeURL(["v1", "recordings", name, "status"]))
        req.timeoutInterval = 15
        authorize(&req)
        do {
            let (data, resp) = try await Uploader.session.data(for: req, delegate: Uploader.originGuard)
            return StatusParser.parse(status: try status(resp), body: data, name: name)
        } catch {
            if isCancellationError(error) { throw CancellationError() }
            throw error
        }
    }
}
