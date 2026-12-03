import Foundation

/// What the device card's one status slot shows while the device is not transferring. The first applicable wins, in the
/// order a person needs it: a running check, a stuck device, the heartbeat note, a link problem, otherwise the headline.
enum DeviceStatusKind: Equatable {
    case checking
    case stuck
    case heartbeatDeclined
    case linkProblem(String)
    case headline

    static func resolve(probing: Bool,
                        stuck: Bool,
                        restartActive: Bool,
                        heartbeatNotice: Bool,
                        linkProblem: String?) -> DeviceStatusKind {
        if probing { return .checking }
        if stuck || restartActive { return .stuck }
        if heartbeatNotice { return .heartbeatDeclined }
        if let problem = linkProblem { return .linkProblem(problem) }
        return .headline
    }
}

/// Whether the update notice is attached to the device card. A required update always is (it explains why sync is
/// unavailable); an optional one never displaces an active transfer.
enum HomeUpdateNotice {
    static func visible(required: Bool, transferActive: Bool) -> Bool {
        return required || !transferActive
    }
}

/// Shared geometry of the recording rows, so every row and separator lines up: a leading lane for the play control
/// (a full 44 pt hit area), the row text starting after it, and the separator starting under the text.
enum RecordingRowMetrics {
    static let horizontalPadding: Double = 16
    static let leadingLane: Double = 44
    static let laneGap: Double = 8
    static let verticalPadding: Double = 10
    static var separatorInset: Double { return horizontalPadding + leadingLane + laneGap }
}
