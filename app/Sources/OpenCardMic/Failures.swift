import Foundation

struct SyncFailure: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { return message }
}

/// A step or wait ran out of time (as opposed to being cancelled or failing).
struct StepTimeout: Error, LocalizedError {
    let what: String
    init(_ what: String) { self.what = what }
    var errorDescription: String? { return "Timed out: \(what)" }
}

/// True for Swift task cancellation and for URLSession's cancelled error.
func isCancellationError(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    if let u = error as? URLError, u.code == .cancelled { return true }
    let ns = error as NSError
    return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
}
