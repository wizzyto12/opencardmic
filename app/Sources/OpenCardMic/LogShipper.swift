import Foundation

/// Sends the new diagnostic log lines to the user's own server, only while "Share diagnostic logs" is on (or for a
/// one-off "Send now"). Incremental per launch, gzip, bounded batches, retried later on failure.
@MainActor
final class LogShipper {
    var config: () -> ServerConfig? = { nil }
    var entries: () -> [LogEntry] = { [] }
    var serials: () -> [String] = { [] }
    var onLog: (String) -> Void = { _ in }

    private(set) var enabled = false
    private var lastID = 0
    private var lastAttempt: Date?
    private var lastFailed = false
    private var inFlight = false
    private var loop: Task<Void, Never>?

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()
    private static let originGuard = OriginGuard()

    private var installID: String {
        let d = UserDefaults.standard
        if let id = d.string(forKey: LogShipping.installKey) { return id }
        let id = UUID().uuidString
        d.set(id, forKey: LogShipping.installKey)
        return id
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        loop?.cancel()
        loop = nil
        guard value else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.ship(force: false)
                try? await Task.sleep(nanoseconds: UInt64(LogShipping.interval * 1_000_000_000))
            }
        }
    }

    /// After a sync or a call recording; the usual spacing rules still apply.
    func requestShip() {
        guard enabled else { return }
        Task { [weak self] in await self?.ship(force: false) }
    }

    /// "Send now": ignores the setting and the spacing. Returns a short result for the caller to log.
    @discardableResult
    func sendNow() async -> String {
        return await ship(force: true)
    }

    @discardableResult
    func ship(force: Bool) async -> String {
        guard !inFlight else { return "Already sending" }
        guard let cfg = config() else { return "No server connected" }
        let now = Date()
        guard LogShipping.shouldAttempt(enabled: enabled, configured: true, lastAttempt: lastAttempt, lastFailed: lastFailed,
                                        now: now, force: force) else { return "Waiting" }
        inFlight = true
        lastAttempt = now
        defer { inFlight = false }
        var sentLines = 0
        for _ in 0..<4 {
            guard let batch = LogShipping.nextBatch(entries: entries(), after: lastID) else { break }
            let text = LogShipping.redacted(batch.text, secrets: [cfg.token])
            do {
                try await upload(text: text, cfg: cfg)
                lastID = batch.lastID
                sentLines += batch.lines
                if lastFailed { onLog("\(LogShipping.uploadLinePrefix): sending again") }
                lastFailed = false
            } catch {
                if !lastFailed || force { onLog("\(LogShipping.uploadLinePrefix) failed: \(shortReason(error))") }
                lastFailed = true
                return "Couldn't send: \(shortReason(error))"
            }
        }
        if force { onLog("\(LogShipping.uploadLinePrefix): sent \(sentLines) line(s)") }
        return sentLines == 0 ? "Nothing new to send" : "Sent \(sentLines) line(s)"
    }

    private func upload(text: String, cfg: ServerConfig) async throws {
        guard let url = ServerEndpoint.url(base: cfg.url, segments: ["v1", "phone", "logs"]) else {
            throw SyncFailure("Invalid server address")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        for (k, v) in LogShipping.headers(install: installID, appVersion: appVersion, serials: serials(), token: cfg.token) {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let body = Gzip.compress(text)
        let (_, resp) = try await LogShipper.session.upload(for: req, from: body, delegate: LogShipper.originGuard)
        guard let http = resp as? HTTPURLResponse else { throw SyncFailure("No HTTP response") }
        guard http.statusCode == 200 else { throw SyncFailure("Server answered \(http.statusCode)") }
    }

    private func shortReason(_ error: Error) -> String {
        return (error as? SyncFailure)?.message ?? (error as NSError).localizedDescription
    }
}
