import Foundation

/// Who wants the single link to the device. Higher rank wins: firmware > call > pair/add > probe/diagnostics/snapshot > sync > status.
enum DeviceOp: Equatable {
    case status, sync, probe, diagnostics, snapshot, pair, add, call, firmware

    var rank: Int {
        switch self {
        case .status: return 0
        case .sync: return 1
        case .probe, .diagnostics, .snapshot: return 2
        case .pair, .add: return 3
        case .call: return 4
        case .firmware: return 5
        }
    }
}

/// Exclusive, serial access to the device link. Replaces checking a different subset of busy flags in every entry point.
/// A holder can be preempted by a higher-ranked operation: its preempt handler is called (once) and the newcomer waits for
/// the release. Equal or lower rank never waits.
final class DeviceLease {
    struct Token: Equatable {
        let id: Int
        let op: DeviceOp
    }

    private var counter = 0
    private(set) var holder: Token?
    private var onPreempt: ((DeviceOp) -> Void)?

    var isFree: Bool { return holder == nil }

    func isHeld(by op: DeviceOp) -> Bool { return holder?.op == op }

    func tryAcquire(_ op: DeviceOp, onPreempt: @escaping (DeviceOp) -> Void = { _ in }) -> Token? {
        guard holder == nil else { return nil }
        counter += 1
        let t = Token(id: counter, op: op)
        holder = t
        self.onPreempt = onPreempt
        return t
    }

    /// Waits for a lower-ranked holder after asking it to stop. Nil when the holder ranks the same or higher, or on timeout.
    /// `waitForSame`: a holder of the very same operation (a cancelled add still tearing its link down) is waited for
    /// without being asked to stop again, so a retry starts only after the old link is confirmed closed.
    func acquire(_ op: DeviceOp, timeout: TimeInterval = 15, waitForSame: Bool = false,
                 onPreempt: @escaping (DeviceOp) -> Void = { _ in }) async -> Token? {
        let deadline = Date().addingTimeInterval(timeout)
        var asked = false
        while true {
            if let t = tryAcquire(op, onPreempt: onPreempt) { return t }
            guard let h = holder else { continue }
            let same = waitForSame && h.op == op
            guard h.op.rank < op.rank || same else { return nil }
            if !asked && !same {
                asked = true
                self.onPreempt?(op)
            }
            if Date() >= deadline { return nil }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Releases only the lease this token names; a stale token is ignored, so releasing twice is harmless.
    func release(_ token: Token?) {
        guard let t = token, holder == t else { return }
        holder = nil
        onPreempt = nil
    }
}
