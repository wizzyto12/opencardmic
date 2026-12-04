import Foundation

/// A recording the card ended by itself or by its button (not one of our own in-flight start/stop transactions).
struct StoppedRecording: Equatable {
    var filename: String?
    var durationS: Int?
}

enum RecordStopClassifier {
    /// Unsolicited `01 01 <state> <filename>` (the card's own cap), already judged a device notice by `RecordFrameClassifier`.
    static func fromNotice(_ reply: StartRecordReply) -> StoppedRecording? {
        guard reply.ok else { return nil }
        return StoppedRecording(filename: reply.filename, durationS: nil)
    }

    /// An `02 00 <status> <dur u16BE> <filename>` frame with no stop of ours in flight or waiting is the card's stop
    /// completion (it also pushes it for a button stop). A refusal (`status` 0) is not a stop.
    static func fromControlFrame(payload: [UInt8], inFlight: Bool, waiterPending: Bool) -> StoppedRecording? {
        if inFlight || waiterPending { return nil }
        guard let r = CardProtocol.parseStopReply(payload), r.ok else { return nil }
        return StoppedRecording(filename: r.filename, durationS: r.durationS)
    }
}

/// What currently holds back an automatic sync.
struct StopSyncBlockers: Equatable {
    var autoSyncOn = true
    var callActive = false
    var runActive = false
    var firmwareBusy = false
    var lockedOrPairing = false
    var background = false
}

/// Debounced "a recording just ended, sync it" request. A stop arms it; further stops push the due time back;
/// holds (a call, a run, OTA, lock/pairing) keep it pending; switching Automatic off or waiting too long drops it.
struct StopSyncPlan: Equatable {
    static let debounce: TimeInterval = 3
    static let retrySpacing: TimeInterval = 5
    static let giveUpAfter: TimeInterval = 600

    enum Action: Equatable {
        case idle
        case wait
        case fire
    }

    private(set) var firstAt: Date?
    private(set) var dueAt: Date?

    var isPending: Bool { return dueAt != nil }

    mutating func noteStop(at now: Date) {
        if firstAt == nil { firstAt = now }
        dueAt = now.addingTimeInterval(StopSyncPlan.debounce)
    }

    /// The sync started: the stop is served.
    mutating func started() { clear() }

    mutating func clear() {
        firstAt = nil
        dueAt = nil
    }

    mutating func evaluate(at now: Date, blockers: StopSyncBlockers) -> Action {
        guard let due = dueAt, let first = firstAt else { return .idle }
        if !blockers.autoSyncOn || now.timeIntervalSince(first) > StopSyncPlan.giveUpAfter {
            clear()
            return .idle
        }
        if now < due { return .wait }
        if blockers.callActive || blockers.runActive || blockers.firmwareBusy || blockers.lockedOrPairing || blockers.background { return .wait }
        // Stays armed (looked at again in `retrySpacing`) until the caller reports that a run really started.
        dueAt = now.addingTimeInterval(StopSyncPlan.retrySpacing)
        return .fire
    }

    /// Seconds until the next look, nil when nothing is pending.
    func nextLook(at now: Date) -> TimeInterval? {
        guard let due = dueAt else { return nil }
        return max(1, min(StopSyncPlan.retrySpacing, due.timeIntervalSince(now)))
    }
}

/// Foreground refresh of the server's first page. Stops in the background; a refresh from any source resets the clock.
struct ServerListPoll: Equatable {
    static let interval: TimeInterval = 30
    static let uploadMinSpacing: TimeInterval = 5

    private(set) var lastRefresh: Date?

    mutating func noteRefresh(at now: Date) { lastRefresh = now }

    /// Seconds to wait before the next poll; nil when polling is off (background, no server, no access).
    func nextDelay(at now: Date, foreground: Bool, hasServer: Bool) -> TimeInterval? {
        guard foreground, hasServer else { return nil }
        guard let last = lastRefresh else { return 0 }
        return max(0, ServerListPoll.interval - now.timeIntervalSince(last))
    }

    /// An upload just succeeded: refresh now unless one ran moments ago (the end-of-run refresh follows anyway).
    func allowsRefreshAfterUpload(at now: Date) -> Bool {
        guard let last = lastRefresh else { return true }
        return now.timeIntervalSince(last) >= ServerListPoll.uploadMinSpacing
    }
}
