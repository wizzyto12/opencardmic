import Foundation
import SwiftUI
import UIKit

/// Owns the bounded log. It is its own observable object, so appending a line never invalidates Home or
/// Settings; the Logs screen alone observes it, and snapshots are published at most every 250 ms while visible.
@MainActor
final class LogStore: ObservableObject {
    @Published private(set) var entries: [LogEntry] = []
    /// True while `copy` exports the log in the background.
    @Published private(set) var isCopying = false

    private var buffer = LogBuffer()
    /// On-disk rotating log (~20 MiB); all its IO runs on `ioQueue`, never on the main actor.
    let persistent: PersistentLog?
    private let ioQueue = DispatchQueue(label: "log-store-io", qos: .utility)
    private var flushScheduled = false
    private var visible = false
    private var dirty = false
    private var scheduled = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        if let dir = base?.appendingPathComponent("logs", isDirectory: true) {
            let log = PersistentLog(files: DirectoryLogFiles(directory: dir))
            persistent = log
            for line in log.tailLines(buffer.maxEntries) { buffer.append(line) }
            let marker = LogStore.timeFormatter.string(from: Date()) + " — app launched —"
            buffer.append(marker)
            log.enqueue(marker)
            scheduleFlush()
        } else {
            persistent = nil
        }
        dirty = true
    }

    var isEmpty: Bool { return buffer.entries.isEmpty }

    func append(_ message: String) {
        let line = LogStore.timeFormatter.string(from: Date()) + " " + message
        #if DEBUG
        print(LogRedactor.redact(line))
        #endif
        let stored = buffer.append(line)
        persistent?.enqueue(stored.text)
        scheduleFlush()
        dirty = true
        if visible { schedulePublish() }
    }

    func setVisible(_ value: Bool) {
        visible = value
        if value { publishNow() }
    }

    /// The current lines for the log shipper (the published `entries` only update while the Logs screen is visible).
    func entries(forShipping: Bool) -> [LogEntry] {
        return buffer.entries
    }

    /// The most recent ~5 MiB of the on-disk log (falls back to the in-memory ring).
    func exportText() -> String {
        guard let persistent = persistent else { return buffer.joined }
        return ioQueue.sync {
            persistent.flush()
            return persistent.exportText()
        }
    }

    /// Writes queued lines now (scene backgrounded, app terminating).
    func flushNow() {
        guard let persistent = persistent else { return }
        let task = UIApplication.shared.beginBackgroundTask(withName: "log-flush")
        ioQueue.async {
            persistent.flush()
            DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(task) }
        }
    }

    /// Blocks until queued lines are on disk (app termination).
    func flushSync() {
        guard let persistent = persistent else { return }
        ioQueue.sync { persistent.flush() }
    }

    /// Flush, then the next block of lines after `cursor` (for the uploader).
    func chunk(after cursor: LogCursor?, maxBytes: Int) async -> LogChunk? {
        guard let persistent = persistent else { return nil }
        return await withCheckedContinuation { cont in
            ioQueue.async {
                persistent.flush()
                cont.resume(returning: persistent.readChunk(after: cursor, maxBytes: maxBytes))
            }
        }
    }

    private func scheduleFlush() {
        guard let persistent = persistent, !flushScheduled else { return }
        flushScheduled = true
        ioQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
            persistent.flush()
            DispatchQueue.main.async { self?.flushScheduled = false; if persistent.hasPending { self?.scheduleFlush() } }
        }
    }

    /// Exports on `ioQueue` (flush + up to ~5 MiB read) and sets the pasteboard on the main actor when done, so the
    /// UI never waits for the disk. `isCopying` is true meanwhile; a second call while copying is ignored.
    func copy(completion: (() -> Void)? = nil) {
        guard !isCopying else { return }
        guard let persistent = persistent else {
            UIPasteboard.general.string = buffer.joined
            completion?()
            return
        }
        isCopying = true
        ioQueue.async { [weak self] in
            persistent.flush()
            let text = persistent.exportText()
            DispatchQueue.main.async {
                UIPasteboard.general.string = text
                self?.isCopying = false
                completion?()
            }
        }
    }

    private func schedulePublish() {
        if scheduled { return }
        scheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            self?.scheduled = false
            self?.publishNow()
        }
    }

    private func publishNow() {
        guard dirty || entries.count != buffer.entries.count else { return }
        dirty = false
        entries = buffer.entries
    }
}

/// High-frequency download progress lives in its own object so settings and logs never re-render with it.
@MainActor
final class TransferModel: ObservableObject {
    @Published var value: TransferProgress?
}
