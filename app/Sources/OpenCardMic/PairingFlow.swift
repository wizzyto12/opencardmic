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
        case .intro, .timedOut, .refused: return 0
        }
    }

    /// Opens the sheet only for a newly discovered "physical pairing is required" event: the device went from
    /// working to needing pairing. Status polls that repeat the same lock never re-present it, and an attempt that
    /// is already running or a firmware install in progress owns its own screen.
    static func shouldPresent(old: CardLockStatus, new: CardLockStatus, suppressed: Bool) -> Bool {
        return !old.isLocked && new == .needsPairing && !suppressed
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
