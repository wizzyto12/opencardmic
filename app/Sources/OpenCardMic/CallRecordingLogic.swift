import Foundation

struct CallRecordingSettings: Equatable {
    var enabled = false
    var hours = RecordingLimit.defaultHours
    var notify = true
    var keepAlive = false

    var timeoutSec: Int { return RecordingLimit.seconds(hours: hours) }

    mutating func normalize() {
        hours = RecordingLimit.clampHours(hours)
    }
}

/// The recording this app started for a call. Persisted so a missed end can still be handled on the next wake.
struct AppRecording: Codable, Equatable {
    var serial: String
    var filename: String?
    var startedAt: Date
}

enum CallAction: Equatable {
    case none
    case start
    case stop
    case forget
}

enum CallNotice {
    static let startedTitle = "Recording call…"
    static let startedBody = "The device is recording this call."
    static let savedTitle = "Call saved"
    static let savedBody = "Downloading the recording from the device."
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
    func needsDeviceState(enabled: Bool, released: Bool, activeCalls: Int) -> Bool {
        if starting { return false }
        if callActive(enabled: enabled, released: released, activeCalls: activeCalls) { return app == nil }
        return app != nil && !released
    }

    mutating func decide(enabled: Bool, released: Bool, activeCalls: Int, device: RecordState?) -> CallAction {
        if starting { return .none }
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

    mutating func started(serial: String, filename: String?, at: Date) {
        starting = false
        app = AppRecording(serial: serial, filename: filename, startedAt: at)
    }

    mutating func startFailed() {
        starting = false
    }

    mutating func finished() {
        starting = false
        app = nil
    }
}
