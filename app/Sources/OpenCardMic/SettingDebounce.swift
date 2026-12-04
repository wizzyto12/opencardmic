import Foundation

/// Coalesces a burst of changes into the latest value, due a fixed time after the last change.
struct SettingDebounce<Value: Equatable> {
    var delay: TimeInterval = 1.0
    private(set) var latest: Value?
    private(set) var changedAt: Date?

    mutating func change(_ value: Value, at now: Date) {
        latest = value
        changedAt = now
    }

    var isPending: Bool { return latest != nil }

    /// Seconds still to wait, 0 when due, nil when nothing is pending. A clock set back counts as just changed.
    func remaining(at now: Date) -> TimeInterval? {
        guard latest != nil, let at = changedAt else { return nil }
        if now < at { return delay }
        return max(0, delay - now.timeIntervalSince(at))
    }

    /// The latest value once it is due; nil before that or when nothing is pending.
    mutating func takeIfDue(at now: Date) -> Value? {
        guard let r = remaining(at: now), r <= 0 else { return nil }
        let v = latest
        latest = nil
        changedAt = nil
        return v
    }
}

/// Retrying an apply that found the device link busy: bounded, fixed spacing.
enum PushRetry {
    static let spacing: TimeInterval = 2
    static let maxAttempts = 10

    static func shouldRetry(attempt: Int) -> Bool { return attempt < maxAttempts }
}
