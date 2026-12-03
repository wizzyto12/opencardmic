import Foundation

/// Pure helpers for the background-wake diagnostics: which lines are written, how often, and the "since background" summary.
enum BeatLogPolicy {
    /// While the app is active a beat is logged at most once a minute; in the background every beat is logged.
    static let activeInterval: TimeInterval = 60

    static func shouldLog(active: Bool, last: Date?, now: Date) -> Bool {
        if !active { return true }
        guard let last = last else { return true }
        return now.timeIntervalSince(last) >= activeInterval || now < last
    }
}

/// A line written at most once per `interval` (rejected notifications would otherwise repeat every beat).
struct LogThrottle {
    var interval: TimeInterval
    private var last: Date?

    init(interval: TimeInterval) { self.interval = interval }

    mutating func allow(at now: Date) -> Bool {
        if let l = last, now >= l, now.timeIntervalSince(l) < interval { return false }
        last = now
        return true
    }
}

/// Counts what arrived while the app was in the background, so the foreground can say what happened meanwhile.
struct BackgroundBeatCounter {
    private(set) var since: Date?
    private(set) var notifications = 0
    private(set) var beats = 0
    private(set) var lastSeq: UInt8?
    private(set) var lastBeatAt: Date?

    mutating func enteredBackground(at: Date) {
        since = at
        notifications = 0
        beats = 0
        lastSeq = nil
    }

    /// A notification (any characteristic) delivered while backgrounded.
    mutating func notification() { if since != nil { notifications += 1 } }

    /// A heartbeat frame. Returns the seconds since the previous beat (nil for the first one seen).
    mutating func beat(seq: UInt8, at now: Date) -> Double? {
        let elapsed = lastBeatAt.map { now.timeIntervalSince($0) }
        lastBeatAt = now
        if since != nil { beats += 1; lastSeq = seq }
        return elapsed
    }

    /// The summary for the return to the foreground, nil when the app was never backgrounded.
    mutating func foreground(at now: Date, linkOpen: Bool) -> String? {
        guard let s = since else { return nil }
        defer { since = nil }
        let secs = Int(now.timeIntervalSince(s).rounded())
        let seq = lastSeq.map { "\($0)" } ?? "none"
        return "Since background (\(secs) s): \(notifications) notification(s), \(beats) heartbeat(s), last seq \(seq), link open: \(linkOpen ? "yes" : "no")"
    }
}

enum WakeLines {
    static func remaining(_ r: Double?) -> String {
        guard let r = r else { return "?" }
        return r > 1e6 ? "unlimited" : String(format: "%.1fs", r)
    }

    /// `B5 #seq state=background remaining=9.8s calls=1`
    static func beat(seq: UInt8, state: String, remaining: Double?, calls: Int) -> String {
        return "B5 #\(seq) state=\(state) remaining=\(Self.remaining(remaining)) calls=\(calls)"
    }

    /// Only for a beat that arrives while the app is not active.
    static func heartbeatWake(elapsed: Double?, seq: UInt8) -> String {
        let e = elapsed.map { String(format: "%.1f s", $0) } ?? "first beat"
        return "Heartbeat wake #\(seq): \(e) since the previous B5"
    }

    /// One call as the observer reports it: id prefix, direction, connected, ended.
    static func call(id: String, outgoing: Bool, connected: Bool, ended: Bool) -> String {
        return "\(id.prefix(8)) \(outgoing ? "out" : "in") connected=\(connected) ended=\(ended)"
    }

    static func callSnapshot(_ calls: [String], state: String) -> String {
        return "Observer calls (\(state)): " + (calls.isEmpty ? "none" : calls.joined(separator: "; "))
    }

    static func disconnect(state: String, error: String?, current: Bool) -> String {
        return "Disconnect callback: state=\(state) current=\(current ? "yes" : "no") error=\(error ?? "none")"
    }

    static func rejected(uuid: String, state: String) -> String {
        return "Notification ignored (not the current peripheral): characteristic \(uuid), state=\(state)"
    }

    static func scene(from: String, to: String) -> String { return "Scene phase: \(from) -> \(to)" }
}

/// How a remembered device is reconnected: while the app is active the connect times out and a scan may follow; in the
/// background a connect to the known peripheral stays pending without a timeout and nothing is scanned.
enum BackgroundLinkPolicy {
    /// A pending connect has no timeout of its own in CoreBluetooth; this is "effectively never" for the app-level wait.
    static let pendingConnect: Double = 7 * 24 * 3600
    static let foregroundConnect: Double = 60

    static func connectTimeout(background: Bool) -> Double {
        return background ? pendingConnect : foregroundConnect
    }

    /// A scan (every 3rd failed attempt while active) is never started in the background: the card advertises no
    /// service filter we could rely on, so an unfiltered background scan would be ignored by iOS anyway.
    static func allowScan(wanted: Bool, background: Bool) -> Bool {
        return wanted && !background
    }
}

enum RestorePolicy {
    /// The restored peripheral that is the stored device, if iOS handed it back.
    static func choose(restored: [UUID], stored: UUID?) -> UUID? {
        guard let stored = stored else { return nil }
        return restored.contains(stored) ? stored : nil
    }
}

enum NotifyLines {
    static func state(uuid: String, notifying: Bool, error: String?, appState: String) -> String {
        return "Notify state \(uuid): isNotifying=\(notifying ? "yes" : "no") error=\(error ?? "none") state=\(appState)"
    }

    static func restored(id: String, peripheralState: String, services: Int, appState: String) -> String {
        return "Restored peripheral \(id.prefix(8)): \(peripheralState), \(services) service(s), state=\(appState)"
    }

    static func pendingConnect(id: String, background: Bool, appState: String) -> String {
        return background ? "Pending connect to \(id.prefix(8)) (no timeout, state=\(appState))"
                          : "Connecting to \(id.prefix(8)) (state=\(appState))"
    }

    static func connected(appState: String, current: Bool) -> String {
        return "Connect callback: state=\(appState) current=\(current ? "yes" : "no")"
    }
}
