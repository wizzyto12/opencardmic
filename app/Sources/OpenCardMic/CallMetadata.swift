import Foundation

enum CallDirection: String, Codable, Equatable {
    case incoming
    case outgoing
}

/// What the app knows about the phone call(s) behind an automatically started recording.
/// iOS does not say which app the call was made with, so that is not recorded.
struct CallInfo: Codable, Equatable {
    var direction: CallDirection
    var callStartedAt: Date
    var callEndedAt: Date?
    var calls: Int = 1
    /// In-app only (not sent to the server): false for an incoming call that was never answered.
    var answered: Bool = true

    var durationSec: Int? {
        guard let end = callEndedAt else { return nil }
        return max(0, Int(end.timeIntervalSince(callStartedAt).rounded()))
    }

    static let headerName = "X-OpenCardMic-Call"

    private static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: d)
    }

    /// Compact JSON for the upload header; nil until the call has ended.
    func headerValue() -> String? {
        guard let end = callEndedAt, let dur = durationSec else { return nil }
        let obj: [String: Any] = [
            "v": 1,
            "trigger": "call",
            "direction": direction.rawValue,
            "call_started_at": CallInfo.iso(callStartedAt),
            "call_ended_at": CallInfo.iso(end),
            "duration_sec": dur,
            "calls": max(1, calls),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

extension CallInfo {
    private enum CodingKeys: String, CodingKey {
        case direction, callStartedAt, callEndedAt, calls, answered
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        direction = try c.decode(CallDirection.self, forKey: .direction)
        callStartedAt = try c.decode(Date.self, forKey: .callStartedAt)
        callEndedAt = try c.decodeIfPresent(Date.self, forKey: .callEndedAt)
        calls = try c.decodeIfPresent(Int.self, forKey: .calls) ?? 1
        answered = try c.decodeIfPresent(Bool.self, forKey: .answered) ?? true
    }
}

struct CountedCall: Equatable {
    let id: String
    let outgoing: Bool
    var connected: Bool = false
}

/// Follows the counted calls and turns each stretch with at least one into a `CallInfo`.
struct CallTracker {
    private(set) var current: CallInfo?
    private var seen: Set<String> = []
    private var adopting = false

    /// After a relaunch mid-call: keep the persisted start, and take the calls seen next as already counted.
    mutating func restore(_ info: CallInfo?) {
        guard let i = info, i.callEndedAt == nil else { return }
        current = i
        seen = []
        adopting = true
    }

    /// Returns the episode that just ended (the counted calls dropped to none), if any.
    /// `connectedSignal`: a call was reported connected, even if it is no longer in `counted` (it may only
    /// be delivered together with its end). Outgoing calls always count as answered: VoIP apps never report it.
    mutating func observe(_ counted: [CountedCall], connectedSignal: Bool = false, now: Date) -> CallInfo? {
        let ids = Set(counted.map { $0.id })
        let answeredNow = connectedSignal || counted.contains { $0.connected || $0.outgoing }
        if answeredNow { current?.answered = true }
        if counted.isEmpty {
            seen = []
            adopting = false
            guard var c = current else { return nil }
            c.callEndedAt = max(now, c.callStartedAt)
            current = nil
            return c
        }
        if current == nil {
            current = CallInfo(direction: counted[0].outgoing ? .outgoing : .incoming, callStartedAt: now,
                               callEndedAt: nil, calls: counted.count, answered: answeredNow)
            seen = ids
            return nil
        }
        if adopting {
            adopting = false
        } else {
            let fresh = ids.subtracting(seen)
            current?.calls += fresh.count
        }
        seen.formUnion(ids)
        return nil
    }
}

/// Call metadata waiting for its recording file to be uploaded; survives relaunch, bounded in age and size.
struct CallMetaStore: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var info: CallInfo
        var savedAt: Date
    }

    private(set) var entries: [String: Entry] = [:]
    static let maxAge: TimeInterval = 30 * 86400
    static let maxCount = 200

    func info(for key: String) -> CallInfo? { return entries[key]?.info }

    mutating func add(key: String, info: CallInfo, now: Date) {
        entries[key] = Entry(info: info, savedAt: now)
        prune(now: now)
    }

    mutating func remove(key: String) { entries[key] = nil }

    mutating func prune(now: Date) {
        entries = entries.filter { now.timeIntervalSince($0.value.savedAt) <= CallMetaStore.maxAge }
        if entries.count > CallMetaStore.maxCount {
            let keep = entries.sorted { $0.value.savedAt > $1.value.savedAt }.prefix(CallMetaStore.maxCount)
            entries = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
    }
}
