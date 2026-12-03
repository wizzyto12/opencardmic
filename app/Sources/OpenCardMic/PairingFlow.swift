import Foundation

/// What the pairing sheet shows. Driven only by what the device reports, never by elapsed time.
enum PairingPhase: Equatable {
    /// "Pair this device with your iPhone." with a Pair button.
    case intro
    /// Waiting for the five button presses; `nil` until the device answered once.
    case waiting(presses: Int?)
    /// Five presses seen; key provisioning and authentication are running.
    case authenticating
    case success
    case timedOut
    case refused
    /// The attempt could not start (the device link is in use). Offers a retry instead of waiting on nothing.
    case busy
}

/// `firmwareInstalled`: the device restarted locked after a firmware install, so the same step reads "Update installed".
enum PairingContext: Equatable {
    case normal
    case firmwareInstalled
}

enum PairingFlow {
    static let requiredPresses = 5

    static func clamp(_ presses: Int) -> Int { return min(max(presses, 0), requiredPresses) }

    /// `nil` presses = no status response yet.
    static func phase(forPresses presses: Int?) -> PairingPhase {
        guard let n = presses else { return .waiting(presses: nil) }
        let c = clamp(n)
        return c >= requiredPresses ? .authenticating : .waiting(presses: c)
    }

    /// Phase for one A8 report. An open window means all five presses were seen (the device resets its counter when it
    /// opens the window), so it never reads as 0 of 5.
    static func phase(forStatus status: CardPairingState) -> PairingPhase {
        return status.windowOpen ? .authenticating : phase(forPresses: status.presses)
    }

    /// The phase after one more A8 report. Once the window opened the dots stay full and the phase stays on provisioning
    /// until the attempt ends: a later or reordered report can never take the marks back.
    static func advance(_ current: PairingPhase, with status: CardPairingState) -> PairingPhase {
        switch current {
        case .authenticating, .success: return current
        default: return phase(forStatus: status)
        }
    }

    /// Phase after a pairing attempt ended in the lock failure `status`. A refusal is distinct; anything else
    /// (window never opened, link problem) reads as a timeout.
    static func phase(afterFailure status: CardLockStatus?) -> PairingPhase {
        return status == .pairRejected ? .refused : .timedOut
    }

    /// Filled dots for the five-dot indicator.
    static func filledDots(_ phase: PairingPhase) -> Int {
        switch phase {
        case .waiting(let n): return clamp(n ?? 0)
        case .authenticating, .success: return requiredPresses
        case .intro, .timedOut, .refused, .busy: return 0
        }
    }

    /// Opens the sheet only for a newly discovered "physical pairing is required" event: the device went from
    /// working to needing pairing. Status polls that repeat the same lock never re-present it, and an attempt that
    /// is already running or a firmware install in progress owns its own screen.
    static func shouldPresent(old: CardLockStatus, new: CardLockStatus, suppressed: Bool) -> Bool {
        return !old.isLocked && new == .needsPairing && !suppressed
    }

    /// Whether the press counter is usable: only once the device answered A8. Before that the sheet is connecting.
    static func countsPresses(_ phase: PairingPhase) -> Bool {
        if case .waiting(let n) = phase { return n != nil }
        return false
    }

    static func progressValue(_ presses: Int?) -> String? {
        guard let n = presses else { return nil }
        return "\(clamp(n)) of \(requiredPresses)"
    }

    static func pressesText(_ presses: Int?) -> String {
        guard let n = presses else { return "Waiting for device…" }
        return "\(clamp(n)) of \(requiredPresses) presses"
    }
}

/// What a locked device still allows. Everything else is suspended in the controller, not only hidden in the UI.
enum LimitedAction: Equatable {
    case showBattery, pair, release, forget
    case sync, autoSync, uploadFromDevice, callRecording, cleanup, diagnostics, firmware, settings, deviceInfo
}

enum LimitedAccess {
    /// The selected, unreleased device is locked and this phone has no working key.
    static func isLimited(lock: CardLockStatus, hasCard: Bool, released: Bool) -> Bool {
        return hasCard && !released && lock.isLocked
    }

    static func allows(_ action: LimitedAction, limited: Bool) -> Bool {
        guard limited else { return true }
        switch action {
        case .showBattery, .pair, .release, .forget: return true
        case .sync, .autoSync, .uploadFromDevice, .callRecording, .cleanup, .diagnostics, .firmware, .settings, .deviceInfo:
            return false
        }
    }
}

enum DeviceRowText {
    /// Second line of a device row in Settings. Never invents a percentage.
    static func subtitle(released: Bool, battery: Int?) -> String {
        switch (released, battery) {
        case (true, let b?): return "Released · \(b)%"
        case (true, nil): return "Released"
        case (false, let b?): return "\(b)%"
        case (false, nil): return "Battery unavailable"
        }
    }

    /// The same line with the charge state after the percentage ("70% · Charging").
    static func subtitle(released: Bool, battery: Int?, indicator: ChargeIndicator?) -> String {
        let base = subtitle(released: released, battery: battery)
        guard battery != nil, let indicator = indicator else { return base }
        return "\(base) · \(indicator.text)"
    }
}

/// Why a pairing attempt was asked for. Logged with the attempt id so a second attempt can be traced to its source.
enum PairingSource: String, Equatable {
    /// The device reported a lock it has no key for.
    case lockDetected
    /// The user tapped Pair.
    case userPair
    /// The user tapped Try Again.
    case retry
    /// A firmware install restarted the device locked.
    case firmwareInstalled
}

/// One consent to run the pairing procedure on one device. It is consumed once; a finished or abandoned attempt leaves
/// nothing behind that a later view appearance could start again.
struct PairingRequest: Equatable {
    let id: Int
    let serial: String
    let source: PairingSource
    let context: PairingContext
}

enum PairingAdmission: Equatable {
    case start(PairingRequest)
    case none
    /// The request was for another device than the selected one.
    case wrongDevice(PairingRequest)
    /// The device is already unlocked and the request came from a lock report that is out of date.
    case stale(PairingRequest)
}

struct PairingRequests: Equatable {
    private(set) var pending: PairingRequest?
    private var counter = 0

    mutating func open(serial: String, source: PairingSource, context: PairingContext) -> PairingRequest {
        counter += 1
        let request = PairingRequest(id: counter, serial: serial, source: source, context: context)
        pending = request
        return request
    }

    /// Hands the request out exactly once, or rejects it. Either way it is gone afterwards.
    mutating func consume(selectedSerial: String?, lock: CardLockStatus) -> PairingAdmission {
        guard let request = pending else { return .none }
        pending = nil
        if request.serial != selectedSerial { return .wrongDevice(request) }
        if request.source == .lockDetected && lock == .unlocked { return .stale(request) }
        return .start(request)
    }

    mutating func clear() { pending = nil }
}
