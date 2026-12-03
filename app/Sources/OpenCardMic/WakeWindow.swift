import Foundation

/// Measures how long the app stays awake after a background BLE wake: a window starts at a wake, a 1-second ticker adds
/// ticks while the process runs, and the window is over when the ticks stop (the app was suspended). The summary is
/// written at the next wake, because a suspended app cannot log.
struct WakeWindow: Equatable {
    var startedAt: Date
    var source: String
    var state: String
    var firstRemaining: Double?
    var lastTick: Date
    var lastRemaining: Double?
    var ticks = 0
    var wakes = 1
    var callEvents = 0
    var extended = false

    init(startedAt: Date, source: String, state: String, remaining: Double?, extended: Bool) {
        self.startedAt = startedAt
        self.source = source
        self.state = state
        self.firstRemaining = remaining
        self.lastTick = startedAt
        self.lastRemaining = remaining
        self.extended = extended
    }

    mutating func tick(at: Date, remaining: Double?) {
        ticks += 1
        lastTick = at
        lastRemaining = remaining
    }

    /// Ticks come every second; a window with no tick for this long has ended (the app was suspended).
    static let gap: TimeInterval = 3.5

    func isOver(at now: Date) -> Bool { return now.timeIntervalSince(lastTick) > WakeWindow.gap }

    var awakeSeconds: Double { return max(0, lastTick.timeIntervalSince(startedAt)) }

    private static func fmt(_ r: Double?) -> String {
        guard let r = r else { return "?" }
        if r > 1e6 { return "unlimited" }
        return String(format: "%.1fs", r)
    }

    /// One compact line per wake.
    func summary() -> String {
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss"
        clock.locale = Locale(identifier: "en_US_POSIX")
        return "Wake window: \(clock.string(from: startedAt)) via \(source) (\(state)), awake \(String(format: "%.1f", awakeSeconds)) s, "
            + "ticks \(ticks), wakes \(wakes), remaining \(WakeWindow.fmt(firstRemaining)) -> \(WakeWindow.fmt(lastRemaining)), "
            + "call events \(callEvents)\(extended ? ", extended" : "")"
    }
}

/// Keeps the open window and decides when a new wake starts a new one.
struct WakeTracker {
    private(set) var window: WakeWindow?

    /// A wake. Returns the summary of the previous window when it had ended (the app was suspended in between).
    mutating func wake(at now: Date, source: String, state: String, remaining: Double?, extended: Bool) -> String? {
        if var w = window, !w.isOver(at: now) {
            w.wakes += 1
            window = w
            return nil
        }
        let finished = window?.summary()
        window = WakeWindow(startedAt: now, source: source, state: state, remaining: remaining, extended: extended)
        return finished
    }

    mutating func tick(at now: Date, remaining: Double?) {
        guard var w = window else { return }
        w.tick(at: now, remaining: remaining)
        window = w
    }

    mutating func callEvent() {
        guard var w = window else { return }
        w.callEvents += 1
        window = w
    }

    /// The summary of the open window (foreground, or on request).
    mutating func closeWindow() -> String? {
        defer { window = nil }
        return window?.summary()
    }
}
