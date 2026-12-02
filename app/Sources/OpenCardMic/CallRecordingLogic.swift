import Foundation

struct CallRecordingSettings: Equatable {
    var enabled = false
    var hours = RecordingLimit.defaultHours
    var notify = true
    var method: CallDetectionMethod = .backgroundAudio
    var heartbeatSeconds = HeartbeatInterval.default

    /// The silent-audio keep-alive runs only for the background-audio method; the heartbeat method needs none.
    var keepAlive: Bool { return enabled && method == .backgroundAudio }
    /// The app is kept reachable in the background by some method (used by the closed-app warning).
    var backgroundServiceActive: Bool { return enabled && method != .ancs }

    var limitSec: Int { return RecordingLimit.seconds(hours: hours) }

    mutating func normalize() {
        hours = RecordingLimit.clampHours(hours)
        heartbeatSeconds = HeartbeatInterval.clamp(heartbeatSeconds)
        if !method.isSelectable { method = .backgroundAudio }
    }
}

/// The recording this app started for a call. Persisted so a missed end can still be handled on the next wake.
struct AppRecording: Codable, Equatable {
    var serial: String
    var filename: String?
    var startedAt: Date
    var limitSec: Int? = nil
    var call: CallInfo? = nil

    func deadline(fallbackLimitSec: Int) -> Date {
        return startedAt.addingTimeInterval(TimeInterval(limitSec ?? fallbackLimitSec))
    }
}

/// The app-side safety limit.
enum LimitClock {
    static func isExpired(_ app: AppRecording, now: Date, fallbackLimitSec: Int) -> Bool {
        return now >= app.deadline(fallbackLimitSec: fallbackLimitSec)
    }

    /// Seconds to sleep before the next check: until the deadline, at most `maxSleep` (the watchdog re-checks).
    static func secondsUntilNextCheck(_ app: AppRecording, now: Date, fallbackLimitSec: Int, maxSleep: Double = 60) -> Double {
        let left = app.deadline(fallbackLimitSec: fallbackLimitSec).timeIntervalSince(now)
        return min(maxSleep, max(1, left))
    }
}

enum StopJudgement: Equatable {
    case stopped
    case refused
    case stillRecording
    case unknown
}

enum RecordStopJudge {
    /// Success sends no reply (only `02 <cmd> 00` on refusal), while a live log also showed a reply with ok=1.
    /// So: ok reply → stopped; otherwise the state read after the command decides.
    static func judge(reply: StopRecordReply?, stateAfter: RecordState?) -> StopJudgement {
        if let r = reply, r.ok { return .stopped }
        if let s = stateAfter {
            if s.isIdle { return .stopped }
            if s == .recording || s == .paused { return reply == nil ? .stillRecording : .refused }
        }
        return reply == nil ? .unknown : .refused
    }
}

enum CallAction: Equatable {
    case none
    case start
    case stop
    case forget
}

/// Every call that has not ended counts from its first event, ringing included: while an incoming call
/// rings iOS interrupts the keep-alive audio and suspends the app, so waiting for "connected" is too late.
enum CallCounting {
    static func counts(outgoing: Bool, connected: Bool, ended: Bool) -> Bool {
        return !ended
    }
}

/// A recording started for an incoming call that nobody answered is deleted from the device again.
enum MissedCallPolicy {
    static func shouldDelete(_ info: CallInfo?, filename: String?) -> Bool {
        guard let info = info, info.callEndedAt != nil, !info.answered, info.direction == .incoming else { return false }
        guard let raw = filename else { return false }
        return !(raw as NSString).lastPathComponent.isEmpty
    }
}

enum CallNotice {
    static let startedTitle = "Recording call…"
    static let startedBody = "The device is recording this call."
    static let savedTitle = "Call saved"
    static let savedBody = "Downloading the recording from the device."
}

enum CallPreemption: Equatable {
    case none
    case stopRunThenStart
}

enum CallPreemptionPolicy {
    /// A call that needs a recording started must not wait for a running sync: the run is stopped (not as a user
    /// Stop, Automatic stays on) and the start follows once it has torn down.
    static func plan(enabled: Bool, released: Bool, activeCalls: Int, appRecording: Bool, runActive: Bool, stopping: Bool) -> CallPreemption {
        guard enabled, !released, activeCalls > 0, !appRecording, runActive, !stopping else { return .none }
        return .stopRunThenStart
    }

    /// Only a user Stop pauses Automatic and ends in "Stopped".
    static func pausesAutomatic(_ reason: StopReason) -> Bool { return reason == .user }
    static func showsStopped(_ reason: StopReason) -> Bool { return reason == .user }
    static func countsAsFailure(_ reason: StopReason) -> Bool { return false }
}

/// Decides what to do about the device for the current call state. It never acts on a recording the user
/// started: only `app` (set by `started`) can be stopped.
struct CallRecordingMachine {
    private(set) var app: AppRecording?
    private(set) var starting = false

    init(app: AppRecording? = nil) {
        self.app = app
    }

    private func callActive(enabled: Bool, released: Bool, activeCalls: Int) -> Bool {
        return enabled && !released && activeCalls > 0
    }

    /// True when `decide` needs the device's record state (so the caller must be connected to ask).
    func needsDeviceState(enabled: Bool, released: Bool, activeCalls: Int, limitExpired: Bool = false) -> Bool {
        if starting { return false }
        if limitExpired && app != nil { return !released }
        if callActive(enabled: enabled, released: released, activeCalls: activeCalls) { return app == nil }
        return app != nil && !released
    }

    mutating func decide(enabled: Bool, released: Bool, activeCalls: Int, device: RecordState?,
                         limitExpired: Bool = false) -> CallAction {
        if starting { return .none }
        if limitExpired && app != nil {
            if released { return .forget }
            guard let d = device else { return .none }
            return d.isIdle ? .forget : .stop
        }
        if callActive(enabled: enabled, released: released, activeCalls: activeCalls) {
            if app != nil { return .none }
            guard let d = device, d.isIdle else { return .none }
            starting = true
            return .start
        }
        guard app != nil else { return .none }
        if released { return .forget }
        guard let d = device else { return .none }
        return d.isIdle ? .forget : .stop
    }

    mutating func started(serial: String, filename: String?, at: Date, limitSec: Int? = nil) {
        starting = false
        app = AppRecording(serial: serial, filename: filename, startedAt: at, limitSec: limitSec)
    }

    /// The device announced that it stopped recording `filename`. True when this was the app-started recording
    /// (it is then cleared and the post-call sync should follow). A user-started recording is never ours.
    mutating func deviceStopped(filename: String?) -> Bool {
        guard let a = app else { return false }
        if let f = filename, let mine = a.filename, f != mine { return false }
        app = nil
        starting = false
        return true
    }

    /// Attaches the call episode to the app-started recording. An episode that already ended is kept
    /// (a later call may begin before the recording is stopped).
    mutating func attachCall(_ info: CallInfo?) {
        guard var a = app, let info = info else { return }
        if let existing = a.call, existing.callEndedAt != nil { return }
        a.call = info
        app = a
    }

    mutating func startFailed() {
        starting = false
    }

    mutating func finished() {
        starting = false
        app = nil
    }
}


/// When to tell the user that closing the app switched call recording off.
enum AppClosedWarning {
    static let identifier = "opencardmic.app-closed"

    /// Only on termination (never normal suspension), only while automatic call recording was on and the keep-alive was
    /// actually running, i.e. the app had been kept alive to catch calls.
    static func shouldPost(callRecordingEnabled: Bool, keepAliveRunning: Bool, terminating: Bool) -> Bool {
        return terminating && callRecordingEnabled && keepAliveRunning
    }
}

/// The screen may only stay awake while a firmware update runs in the foreground.
enum IdleTimerPolicy {
    static func shouldDisable(firmwareBusy: Bool, appPhase: AppPhase) -> Bool {
        return firmwareBusy && appPhase == .active
    }
}
