import Foundation

enum StopState: Equatable {
    case none
    case stopping
    case stopped
}

enum StopReason: Equatable {
    case user
    case background
    case release
    case preemptedByCall
    case firmware
}

enum AppPhase: Equatable {
    case active
    case inactive
    case background
}

enum BackgroundAction: Equatable {
    case none
    case resume
    case stopRun
}

enum LifecyclePolicy {
    /// Only an actual background transition interrupts a run; `.inactive` (permission prompt, Control Center,
    /// app switcher) must not.
    static func action(from old: AppPhase, to new: AppPhase) -> BackgroundAction {
        switch new {
        case .background: return .stopRun
        case .active: return old == .background ? .resume : .none
        case .inactive: return .none
        }
    }
}

/// Generation + Stop state for one run at a time. Stop is idempotent; a stopped run never restarts itself.
struct RunControl {
    private(set) var generation = 0
    private(set) var running = false
    private(set) var stopState: StopState = .none
    private(set) var stopReason: StopReason?

    var canStart: Bool { return !running }

    mutating func begin() -> Int {
        generation += 1
        running = true
        stopState = .none
        stopReason = nil
        return generation
    }

    /// True only for the first request during a run.
    @discardableResult
    mutating func requestStop(_ reason: StopReason) -> Bool {
        guard running, stopState == .none else { return false }
        stopState = .stopping
        stopReason = reason
        generation += 1
        return true
    }

    /// Callbacks, checks and results from an older generation are ignored.
    func isCurrent(_ g: Int) -> Bool {
        return running && stopState == .none && g == generation
    }

    mutating func finish() {
        if stopState == .stopping {
            stopState = stopReason == .user ? .stopped : .none
        }
        running = false
    }

    mutating func clearStopped() {
        if stopState == .stopped { stopState = .none }
    }
}
