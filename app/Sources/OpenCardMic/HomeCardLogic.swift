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

/// Shared geometry of the recording rows (the board's): a 44 pt lane for the play control, the text after an 8 pt gap, and
/// the separator starting under the text and ending at the trailing padding, the same for every row.
enum RecordingRowMetrics {
    static let leadingPadding: Double = 8
    static let trailingPadding: Double = 14
    static let leadingLane: Double = 44
    static let laneGap: Double = 8
    static let verticalPadding: Double = 12
    static var separatorInset: Double { return leadingPadding + leadingLane + laneGap }
    /// Row height with the usual two text lines (44 lane + padding): ~68 pt.
    static var minimumHeight: Double { return leadingLane + 2 * verticalPadding }
}
