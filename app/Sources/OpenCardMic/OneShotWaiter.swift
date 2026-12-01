import Foundation

/// A single pending wait whose continuation is resumed exactly once: by a matching completion, a
/// timeout, an explicit failure, or task cancellation. All mutation happens on the main actor, so a
/// racing callback, timer and cancel can never resume the continuation twice, and a second wait can
/// never overwrite an occupied one.
@MainActor
final class OneShotWaiter<Value> {
    private struct Pending {
        let id: Int
        let tag: String
        let cont: CheckedContinuation<Value, Error>
        var timer: Task<Void, Never>?
    }

    private var pending: Pending?
    private var seq = 0

    var isPending: Bool { return pending != nil }
    var pendingTag: String? { return pending?.tag }

    /// Registers the wait, then runs `start`. Throws `CancellationError` when the task is cancelled
    /// (before or during the wait). `onTimeout` supplies the result used when `timeout` seconds pass.
    func wait(tag: String,
              timeout: Double,
              onTimeout: @escaping @MainActor () -> Result<Value, Error>,
              start: () -> Void) async throws -> Value {
        try Task.checkCancellation()
        guard pending == nil else {
            throw SyncFailure("Another step is still pending (\(pending?.tag ?? "?"))")
        }
        seq += 1
        let id = seq
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Value, Error>) in
                let timer = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                    if Task.isCancelled { return }
                    self?.resolve(id: id, onTimeout())
                }
                pending = Pending(id: id, tag: tag, cont: c, timer: timer)
                start()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resolve(id: id, .failure(CancellationError()))
            }
        }
    }

    private func resolve(id: Int, _ result: Result<Value, Error>) {
        guard let p = pending, p.id == id else { return }
        pending = nil
        p.timer?.cancel()
        p.cont.resume(with: result)
    }

    /// Completes the pending wait only when its tag matches. Returns whether it was accepted.
    @discardableResult
    func complete(tag: String, _ result: Result<Value, Error>) -> Bool {
        guard let p = pending, p.tag == tag else { return false }
        resolve(id: p.id, result)
        return true
    }

    /// Resolves whatever is pending, whatever its tag (a dropped link, power loss, an operation reset).
    @discardableResult
    func resolveAny(_ result: Result<Value, Error>) -> Bool {
        guard let p = pending else { return false }
        resolve(id: p.id, result)
        return true
    }
}
