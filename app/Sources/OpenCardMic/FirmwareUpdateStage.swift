import Foundation

/// The one Device Update surface as a state machine: every step the user can see, derived from the controller's state.
/// Pure so the order and the rules (what locks the sheet, what never auto-closes) are tested without a device.
enum FirmwareUpdateStage: Equatable {
    /// Looking for a release or reading the device.
    case checking
    case upToDate
    case ready
    /// A requirement is unmet (battery, recording, storage, a call); Install stays off and the reason is shown.
    case blocked
    case downloading
    case installing
    case restarting
    /// The device restarted locked; the five presses happen on this same surface.
    case pairAgain
    case verifying
    case done
    case failed

    static func resolve(state: FirmwareUiState, hasRelease: Bool, checking: Bool, slot: FirmwareSlot?) -> FirmwareUpdateStage {
        switch state {
        case .running(let progress):
            switch progress.phase {
            case .downloading: return .downloading
            case .installing: return .installing
            case .restarting: return .restarting
            }
        case .pairing: return .pairAgain
        case .verifying: return .verifying
        case .done: return .done
        case .failed: return .failed
        case .ready:
            if !hasRelease { return checking ? .checking : .upToDate }
            switch slot {
            case .some(.clear): return .ready
            case .some(.checking), .some(.readFailed), .none: return checking || slot == nil ? .checking : .blocked
            case .some(.blocker): return .blocked
            }
        }
    }

    /// While true the sheet cannot be dismissed, swiped away or popped: the device is being written or restarted.
    var isLocked: Bool {
        switch self {
        case .downloading, .installing, .restarting: return true
        default: return false
        }
    }

    /// Success and failure stay until the user acts on them; nothing closes by itself.
    var autoCloses: Bool { return false }

    /// Steps after which the user may leave without affecting the device.
    var isTerminal: Bool { return self == .done || self == .failed || self == .upToDate }

    /// Order of the happy path, for tests and progress affordances. Off-path stages return nil.
    var pathIndex: Int? {
        switch self {
        case .checking: return 0
        case .ready, .blocked: return 1
        case .downloading: return 2
        case .installing: return 3
        case .restarting: return 4
        case .pairAgain: return 5
        case .verifying: return 6
        case .done: return 7
        case .upToDate, .failed: return nil
        }
    }
}

enum FirmwareFailureCaption {
    /// The failure reason alone. Whether the device kept the old version is not asserted: after the apply trigger that is
    /// unknown, and before it the reason says what happened.
    static func make(reason: String) -> String {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Your installed version must be checked before retrying." : trimmed
    }
}

/// The text of every stage (board `fwData`), kept apart from the view so it can be checked.
enum UpdateCopy {
    static func heading(_ stage: FirmwareUpdateStage, required: Bool) -> (title: String, caption: String?) {
        switch stage {
        case .checking: return (Copy.Update.checkingDevice, nil)
        case .upToDate: return (Copy.Update.upToDate, nil)
        case .ready, .blocked: return (required ? Copy.Update.required : Copy.Update.available, Copy.Update.keepDeviceNear)
        case .downloading: return (Copy.Update.downloading, Copy.Update.keepDeviceNear)
        case .installing: return (Copy.Update.installing, Copy.Update.keepPhoneNear)
        case .restarting: return (Copy.Update.restarting, Copy.Update.reconnectsAutomatically)
        case .pairAgain: return (Copy.Update.pairToFinish, Copy.Update.pressToReconnect)
        case .verifying: return (Copy.Update.checking, Copy.Update.waitingForVersion)
        case .done: return (Copy.Update.deviceUpdated, Copy.Update.readyToSync)
        case .failed: return (Copy.Update.failedTitle, nil)
        }
    }

    /// The version line under the name. After the apply trigger the old number is stale, so it is shown only before it.
    static func showsInstalledVersion(_ stage: FirmwareUpdateStage) -> Bool {
        switch stage {
        case .ready, .blocked, .downloading, .installing: return true
        default: return false
        }
    }

    /// Which stages offer the leading "Later" button (board: ready, blocked, failed).
    static func offersLater(_ stage: FirmwareUpdateStage) -> Bool {
        return stage == .ready || stage == .blocked || stage == .failed
    }
}
