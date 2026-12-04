import Foundation

/// When the app looks for new recordings. The card pushes what changes (stops, battery, USB), so the schedule keeps
/// only a slow safety net and reconciles once whenever a connection opens.
enum SyncSchedule {
    /// The only timer: a sync attempt every hour in any app state (no 3-minute timer).
    static let safetyNetInterval: TimeInterval = 3600
    /// A connection that opens soon after a run ended has just been reconciled by that run.
    static let reconcileSpacing: TimeInterval = 300

    static func reconcileDue(lastSyncEnd: Date?, now: Date) -> Bool {
        guard let last = lastSyncEnd else { return true }
        return now < last || now.timeIntervalSince(last) >= reconcileSpacing
    }
}

/// What a run may ask of the network. A run with nothing to upload and nothing new on the card stays off it.
enum ServerContactPolicy {
    /// Before the card is read: always for an upload-only run and for anything on screen (the banner shows the answer),
    /// in the background only when files already wait locally.
    static func checkUpFront(uploadsOnly: Bool, foreground: Bool, localFilesWaiting: Bool) -> Bool {
        return uploadsOnly || foreground || localFilesWaiting
    }

    /// After the card's list is read: the server is asked only about files the receipts cannot already vouch for.
    static func needsServer(cardFiles: Int, provenFiles: Int) -> Bool {
        return provenFiles < cardFiles
    }

    /// The server list is re-read after a run in the foreground, or in the background when something moved.
    static func refreshListAfterRun(foreground: Bool, downloaded: Int, uploaded: Int) -> Bool {
        return foreground || downloaded > 0 || uploaded > 0
    }
}

/// Failed and waiting uploads are retried when the network comes back, not on a timer.
struct NetworkRetryPolicy: Equatable {
    static let spacing: TimeInterval = 30

    private var satisfied: Bool?
    private var lastRetry: Date?

    /// A path update. True when the network just became usable and something waits for it.
    mutating func update(satisfied now: Bool, uploadsWaiting: Bool, at time: Date) -> Bool {
        let was = satisfied
        satisfied = now
        guard now, was == false, uploadsWaiting else { return false }
        if let last = lastRetry, time >= last, time.timeIntervalSince(last) < NetworkRetryPolicy.spacing { return false }
        lastRetry = time
        return true
    }
}

extension FirmwarePolicy {
    /// In the background only the daily check (and a user's explicit one) goes to the server; an "appeared" check belongs
    /// to the screen being open.
    static func mayCheck(trigger: CheckTrigger, background: Bool) -> Bool {
        return !background || trigger != .appeared
    }

    static let dailyInterval: TimeInterval = 24 * 3600
}

/// B7/B8 are read when the heartbeat looks unhealthy, not whenever the app comes back.
enum HeartbeatHealth {
    static let missedFactor = 2.5

    static func shouldReadDiagnostics(heartbeatMethod: Bool, declined: Bool, intervalSeconds: Int, lastBeat: Date?, now: Date) -> Bool {
        guard heartbeatMethod, !declined, intervalSeconds > 0 else { return false }
        guard let last = lastBeat else { return true }
        return now.timeIntervalSince(last) > missedFactor * Double(intervalSeconds)
    }
}

/// Log lines are shipped less often in the background.
extension LogShipping {
    static let backgroundInterval: TimeInterval = 1800
    static func spacing(background: Bool) -> TimeInterval { return background ? backgroundInterval : 60 }
    static func loopInterval(background: Bool) -> TimeInterval { return background ? backgroundInterval : interval }
}

/// One line per hour instead of lines per beat; the detail stays for a short window around a call event or a gap.
struct BeatSummary: Equatable {
    static let detailWindow: TimeInterval = 120
    static let interval: TimeInterval = 3600

    private(set) var periodStart: Date?
    private(set) var beats = 0
    private(set) var gaps = 0
    private(set) var missed = 0
    private(set) var callEvents = 0
    private(set) var lastEventAt: Date?

    mutating func noteBeat(missed gap: Int, at now: Date) {
        if periodStart == nil { periodStart = now }
        beats += 1
        if gap > 0 {
            gaps += 1
            missed += gap
            lastEventAt = now
        }
    }

    mutating func noteCallEvent(at now: Date) {
        if periodStart == nil { periodStart = now }
        callEvents += 1
        lastEventAt = now
    }

    func detailWanted(at now: Date) -> Bool {
        guard let e = lastEventAt else { return false }
        return now < e || now.timeIntervalSince(e) <= BeatSummary.detailWindow
    }

    func due(at now: Date) -> Bool {
        guard let s = periodStart else { return false }
        return now >= s.addingTimeInterval(BeatSummary.interval)
    }

    mutating func line(at now: Date) -> String? {
        guard let s = periodStart, beats > 0 || callEvents > 0 else { return nil }
        let minutes = max(1, Int((now.timeIntervalSince(s) / 60).rounded()))
        let text = "Heartbeat, last \(minutes) min: \(beats) beat(s), \(gaps) gap(s) (\(missed) missed), \(callEvents) call event(s)"
        self = BeatSummary()
        return text
    }
}

enum NetKind: String, CaseIterable {
    case sync, list, upload, logs, firmware
}

/// What the app spent in the last hour, written as one log line.
struct EnergyMeter: Equatable {
    static let interval: TimeInterval = 3600
    static let foregroundSpacing: TimeInterval = 60

    private(set) var periodStart: Date?
    private(set) var lastLine: Date?
    private var lastTick: Date?
    private var lastWake: Date?
    private(set) var awakeSeconds: Double = 0
    private(set) var wakes = 0
    private(set) var beats = 0
    private(set) var syncRuns = 0
    private(set) var requests: [NetKind: Int] = [:]

    mutating func start(at now: Date) {
        if periodStart == nil { periodStart = now }
        if lastTick == nil { lastTick = now }
    }

    /// Time in the background counts as awake while the keep-alive audio runs; otherwise only the bursts of the wakes do.
    mutating func tick(at now: Date, background: Bool, keepAlive: Bool) {
        start(at: now)
        defer { lastTick = now }
        guard background, keepAlive, let last = lastTick, now > last else { return }
        awakeSeconds += min(now.timeIntervalSince(last), 3600)
    }

    mutating func noteWake(at now: Date, background: Bool, keepAlive: Bool, beat: Bool) {
        start(at: now)
        wakes += 1
        if beat { beats += 1 }
        if background, !keepAlive {
            awakeSeconds += lastWake.map { min(max(0, now.timeIntervalSince($0)), 10) } ?? 1
        }
        lastWake = now
    }

    mutating func noteRequest(_ kind: NetKind) { requests[kind, default: 0] += 1 }
    mutating func noteSyncRun() { syncRuns += 1 }

    func due(at now: Date, foregroundReturn: Bool) -> Bool {
        guard let reference = lastLine ?? periodStart else { return foregroundReturn }
        let since = now.timeIntervalSince(reference)
        if since < 0 { return true }
        if foregroundReturn { return lastLine == nil || since >= EnergyMeter.foregroundSpacing }
        return since >= EnergyMeter.interval
    }

    mutating func line(at now: Date, phoneBattery: Int?, phoneCharging: Bool, cardBattery: Int?, method: String) -> String {
        let net = NetKind.allCases.map { "\($0.rawValue) \(requests[$0] ?? 0)" }.joined(separator: ", ")
        let phone = phoneBattery.map { "\($0)%" } ?? "?"
        let card = cardBattery.map { "\($0)%" } ?? "?"
        let text = "Meter: background awake \(Int(awakeSeconds.rounded())) s, \(wakes) wake(s), \(beats) beat(s), network [\(net)], "
            + "\(syncRuns) sync run(s), phone \(phone)\(phoneCharging ? " charging" : ""), card \(card), \(method)"
        self = EnergyMeter()
        periodStart = now
        lastTick = now
        lastLine = now
        return text
    }
}
