import Foundation

/// Decides whether the next batch may still go out: not cancelled, still opted in (or an explicit "Send now"), and the
/// server is still the one the run started with.
enum ShipGate {
    static func mayContinue(cancelled: Bool, force: Bool, enabled: Bool, captured: ServerConfig, current: ServerConfig?,
                            generation: Int = 0, currentGeneration: Int = 0) -> Bool {
        return !cancelled && (force || enabled) && current == captured && generation == currentGeneration
    }
}

/// Sends the new diagnostic log lines to the user's own server, only while "Share diagnostic logs" is on (or for a
/// one-off "Send now"). Incremental, bounded batches, retried later on failure. Turning it off or removing/replacing
/// the server cancels every running upload.
@MainActor
final class LogShipper {
    var config: () -> ServerConfig? = { nil }
    var entries: () -> [LogEntry] = { [] }
    var onLog: (String) -> Void = { _ in }
    var isBackground: () -> Bool = { false }
    /// Disk-backed source: the next block after a cursor (flushes pending lines first), and the persisted cursor.
    var fileChunk: ((_ after: LogCursor?, _ maxBytes: Int) async -> LogChunk?)?
    var loadCursor: () -> LogCursor? = { nil }
    var saveCursor: (LogCursor) -> Void = { _ in }
    var send: (_ text: String, _ cfg: ServerConfig) async throws -> Void = { _, _ in }

    private(set) var enabled = false
    private var lastID = 0
    private var fileCursor: LogCursor?
    private var fileCursorLoaded = false
    private var lastAttempt: Date?
    private var lastFailed = false
    private var inFlight = false
    private var loop: Task<Void, Never>?
    private var autoTasks: [UUID: Task<Void, Never>] = [:]
    private var manualTasks: [UUID: Task<String, Never>] = [:]
    private var generation = 0

    func setEnabled(_ value: Bool) {
        enabled = value
        cancelRunning()
        guard value else { return }
        let gen = generation
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.ship(force: false)
                let wait = LogShipping.loopInterval(background: self?.isBackground() ?? false)
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                if self?.generation != gen { return }
            }
        }
    }

    /// The server was removed or replaced: nothing already running may continue to the old one.
    func serverChanged() {
        let wasEnabled = enabled
        cancelRunning()
        if wasEnabled { setEnabled(true) }
    }

    private func cancelRunning() {
        generation += 1
        loop?.cancel()
        loop = nil
        for t in autoTasks.values { t.cancel() }
        autoTasks = [:]
        for t in manualTasks.values { t.cancel() }
    }

    var runningTaskCount: Int { return autoTasks.count + manualTasks.count + (loop == nil ? 0 : 1) }

    /// After a sync or a call recording; the usual spacing rules still apply.
    func requestShip() {
        guard enabled else { return }
        let id = UUID()
        autoTasks[id] = Task { [weak self] in
            await self?.ship(force: false)
            self?.autoTasks[id] = nil
        }
    }

    /// "Send now": ignores the setting and the spacing.
    @discardableResult
    func sendNow() async -> String {
        let id = UUID()
        let task = Task { [weak self] in await self?.ship(force: true) ?? "Stopped" }
        manualTasks[id] = task
        let result = await task.value
        manualTasks[id] = nil
        return result
    }

    @discardableResult
    func ship(force: Bool) async -> String {
        guard !inFlight else { return "Already sending" }
        guard let cfg = config() else { return "No server connected" }
        let now = Date()
        guard LogShipping.shouldAttempt(enabled: enabled, configured: true, lastAttempt: lastAttempt, lastFailed: lastFailed,
                                        now: now, force: force, spacing: LogShipping.spacing(background: isBackground())) else { return "Waiting" }
        let gen = generation
        inFlight = true
        lastAttempt = now
        defer { inFlight = false }
        var sentLines = 0
        for _ in 0..<(fileChunk == nil ? 4 : 16) {
            guard ShipGate.mayContinue(cancelled: Task.isCancelled, force: force, enabled: enabled, captured: cfg, current: config(),
                                       generation: gen, currentGeneration: generation) else {
                return "Stopped"
            }
            let batch: LogShipping.Batch
            var newCursor: LogCursor?
            if let fileChunk = fileChunk {
                if !fileCursorLoaded { fileCursor = loadCursor(); fileCursorLoaded = true }
                guard let chunk = await fileChunk(fileCursor, LogShipping.maxBatchBytes) else { break }
                let lines = chunk.text.split(separator: "\n", omittingEmptySubsequences: true)
                let meaningful = lines.contains { !LogShipping.isShipperLine(String($0)) }
                let body = chunk.dropped ? "# older lines were rotated away on the phone before they could be sent\n" + chunk.text : chunk.text
                batch = LogShipping.Batch(text: body, lastID: 0, lines: chunk.lines)
                newCursor = chunk.next
                if !meaningful {
                    fileCursor = chunk.next
                    saveCursor(chunk.next)
                    continue
                }
            } else {
                guard let b = LogShipping.nextBatch(entries: entries(), after: lastID) else { break }
                batch = b
            }
            let text = LogShipping.redacted(batch.text, secrets: [cfg.token])
            do {
                try await send(text, cfg)
                guard ShipGate.mayContinue(cancelled: Task.isCancelled, force: force, enabled: enabled, captured: cfg, current: config(),
                                       generation: gen, currentGeneration: generation) else {
                    return "Stopped"
                }
                if let c = newCursor {
                    fileCursor = c
                    saveCursor(c)
                } else {
                    lastID = batch.lastID
                }
                sentLines += batch.lines
                if lastFailed { onLog("\(LogShipping.uploadLinePrefix): sending again") }
                lastFailed = false
            } catch {
                if Task.isCancelled { return "Stopped" }
                if !lastFailed || force { onLog("\(LogShipping.uploadLinePrefix) failed: \(Self.shortReason(error))") }
                lastFailed = true
                return "Couldn't send: \(Self.shortReason(error))"
            }
        }
        if force { onLog("\(LogShipping.uploadLinePrefix): sent \(sentLines) line(s)") }
        return sentLines == 0 ? "Nothing new to send" : "Sent \(sentLines) line(s)"
    }

    private static func shortReason(_ error: Error) -> String {
        return (error as? SyncFailure)?.message ?? (error as NSError).localizedDescription
    }
}
