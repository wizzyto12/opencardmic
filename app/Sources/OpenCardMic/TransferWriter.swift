import Foundation

enum WriterFailure: Error, LocalizedError {
    case exceeded(limit: Int)
    case backlog
    case io(String)
    case aborted

    var errorDescription: String? {
        switch self {
        case .exceeded: return "The device sent more data than expected"
        case .backlog: return "Storage can't keep up with the transfer"
        case .io(let m): return "Couldn't write the recording: \(m)"
        case .aborted: return "Cancelled"
        }
    }
}

/// Serial, bounded, FIFO file writer for incoming BLE notifications. `append` never touches the disk: it
/// coalesces small packets into batches and hands each batch to one serial queue that owns the file handle.
/// If the disk falls more than `maxQueuedBytes` behind, the transfer fails instead of dropping audio.
/// The lock-protected state plus the single queue are why `@unchecked Sendable` is safe here.
final class TransferWriter: @unchecked Sendable {
    struct Limits {
        var batchBytes = 32 * 1024
        var maxQueuedBytes = 4 * 1024 * 1024
    }

    let url: URL
    private let limits: Limits
    private let maxBytes: Int
    private let queue: DispatchQueue
    private let lock = NSLock()
    private let handle: FileHandle
    private let writeGate: DispatchSemaphore?

    private var batch = Data()
    private var queuedBytes = 0
    private var received = 0
    private var lastAppendAt = Date()
    private var failure: WriterFailure?
    private var closed = false

    /// Creates `url` (truncating any old file) and opens it. `writeGate` lets tests stall the queue.
    init(url: URL, maxBytes: Int, limits: Limits = Limits(), writeGate: DispatchSemaphore? = nil) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        guard fm.createFile(atPath: url.path, contents: nil) else {
            throw SyncFailure("Couldn't create file \(url.lastPathComponent)")
        }
        self.url = url
        self.limits = limits
        self.maxBytes = maxBytes
        self.writeGate = writeGate
        self.handle = try FileHandle(forWritingTo: url)
        self.queue = DispatchQueue(label: "opencardmic.writer.\(url.lastPathComponent)")
    }

    /// Wraps an already open handle (tests: /dev/full).
    init(handle: FileHandle, url: URL, maxBytes: Int, limits: Limits = Limits(), writeGate: DispatchSemaphore? = nil) {
        self.url = url
        self.limits = limits
        self.maxBytes = maxBytes
        self.writeGate = writeGate
        self.handle = handle
        self.queue = DispatchQueue(label: "opencardmic.writer.\(url.lastPathComponent)")
    }

    var receivedBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    var lastAppend: Date {
        lock.lock()
        defer { lock.unlock() }
        return lastAppendAt
    }

    var currentFailure: WriterFailure? {
        lock.lock()
        defer { lock.unlock() }
        return failure
    }

    func append(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        if failure != nil || closed { return }
        lastAppendAt = Date()
        received += data.count
        if received > maxBytes {
            failure = .exceeded(limit: maxBytes)
            batch = Data()
            return
        }
        batch.append(data)
        if batch.count >= limits.batchBytes {
            flushLocked()
        }
    }

    private func flushLocked() {
        if batch.isEmpty { return }
        let chunk = batch
        batch = Data()
        if queuedBytes + chunk.count > limits.maxQueuedBytes {
            failure = .backlog
            return
        }
        queuedBytes += chunk.count
        queue.async { [self] in
            writeGate?.wait()
            lock.lock()
            let skip = failure != nil
            lock.unlock()
            if !skip {
                do {
                    try handle.write(contentsOf: chunk)
                } catch {
                    lock.lock()
                    if failure == nil { failure = .io(error.localizedDescription) }
                    lock.unlock()
                }
            }
            lock.lock()
            queuedBytes -= chunk.count
            lock.unlock()
        }
    }

    private func sealForFinish() {
        lock.lock()
        defer { lock.unlock() }
        if failure == nil && !closed { flushLocked() }
        closed = true
    }

    private func sealForAbort() {
        lock.lock()
        defer { lock.unlock() }
        if failure == nil { failure = .aborted }
        closed = true
        batch = Data()
    }

    /// Flushes the tail, waits for every queued write, closes the file and returns the byte count.
    /// Throws the first failure; the incomplete file is left for the caller to discard.
    func finish() async throws -> Int {
        sealForFinish()
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<Int, Error>) in
            queue.async { [self] in
                do {
                    try handle.close()
                } catch {
                    lock.lock()
                    if failure == nil { failure = .io(error.localizedDescription) }
                    lock.unlock()
                }
                lock.lock()
                let f = failure
                let n = received
                lock.unlock()
                if let f = f {
                    c.resume(throwing: f)
                } else {
                    c.resume(returning: n)
                }
            }
        }
    }

    /// Drops queued data, closes the handle and deletes the file. Safe to call more than once.
    func abort() async {
        sealForAbort()
        let target = url
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                try? handle.close()
                try? FileManager.default.removeItem(at: target)
                c.resume()
            }
        }
    }
}
