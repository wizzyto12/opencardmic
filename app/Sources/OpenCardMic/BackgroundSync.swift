import Foundation

/// When a sync may run while the app is not on screen. A run that is already going is never stopped by the app going to
/// the background; a new one starts there only when the app is awake anyway for call detection.
enum BackgroundSyncPolicy {
    /// Call recording is on and something keeps the app running: the keep-alive audio, an armed heartbeat, or an open link.
    static func awakeForCalls(callRecordingEnabled: Bool, keepAliveRunning: Bool, heartbeatArmed: Bool, linkOpen: Bool) -> Bool {
        return callRecordingEnabled && (keepAliveRunning || heartbeatArmed || linkOpen)
    }

    /// Foreground: as always. Background: only when awake for calls.
    static func mayStart(phase: AppPhase, awakeForCalls: Bool) -> Bool {
        return phase != .background || awakeForCalls
    }

    /// A call that is going on (or about to be recorded) is served first; the sync waits for its end.
    static func deferredByCall(callRecordingEnabled: Bool, activeCalls: Int, appRecording: Bool) -> Bool {
        return appRecording || (callRecordingEnabled && activeCalls > 0)
    }
}

/// One pending local notification, re-dated every time the app proves it is alive. If the app is killed nothing
/// re-dates it and it fires; while the app lives it never gets the chance.
struct DeadManSwitch: Equatable {
    static let identifier = "opencardmic.app-closed"
    static let delay: TimeInterval = 300
    /// Re-dating more often than this adds nothing: the pending one is always at least `delay - minSpacing` away.
    static let minSpacing: TimeInterval = 45

    enum Action: Equatable {
        case none
        case schedule
        case cancel
    }

    private(set) var scheduledAt: Date?

    mutating func touch(wanted: Bool, force: Bool = false, now: Date) -> Action {
        guard wanted else {
            defer { scheduledAt = nil }
            return scheduledAt == nil && !force ? .none : .cancel
        }
        if !force, let last = scheduledAt, now.timeIntervalSince(last) < DeadManSwitch.minSpacing, now >= last { return .none }
        scheduledAt = now
        return .schedule
    }

    /// The notification was removed from outside (launch clears it); the next touch schedules again.
    mutating func reset() { scheduledAt = nil }
}

/// One writer at a time, in arrival order. A second write while one waits for the card's answer would fail with
/// "another step is still pending" and retry the other write type.
@MainActor
final class AsyncGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isBusy: Bool { return busy }

    func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
