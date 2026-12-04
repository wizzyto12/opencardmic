import Foundation

/// What the card pushes on its own: `E1 <percent> <charging>` when the battery or the charger changes, `21 <state>` when
/// the USB disk mode starts or ends (00 = ended), `00 <state> <dur u16BE> <name>` when the record state changes and
/// `B5 <seq> <record-state> <battery%>` as the heartbeat. `<charging>` follows the 24 read: 1 = on the charger.
enum CardPush: Equatable {
    case battery(percent: Int, charging: Bool?)
    case usb(Bool)
    case record(RecordStateReport)
    case heartbeat(battery: Int, recordState: Int)
}

extension CardProtocol {
    static let opUsbDisk: UInt8 = 0x21

    /// E1 payload (opcode removed). 0 and anything above 100 is no reading.
    static func parseBatteryFrame(_ payload: [UInt8]) -> CardPush? {
        guard let p = payload.first, (1...100).contains(Int(p)) else { return nil }
        return .battery(percent: Int(p), charging: payload.count >= 2 ? payload[1] == 1 : nil)
    }

    /// 21 payload (opcode removed): 00 = the disk mode ended, anything else = it is on.
    static func parseUsbDiskFrame(_ payload: [UInt8]) -> CardPush? {
        guard let s = payload.first else { return nil }
        return .usb(s != 0)
    }
}

enum LiveTelemetry {
    /// The frames that carry their own telemetry, parsed from the opcode and payload as `handleFeedback` sees them.
    /// 00 and B5 are routed on their own paths; this covers the two that used to fall through to `deliver`.
    static func parse(op: UInt8, payload: [UInt8]) -> CardPush? {
        switch op {
        case CardProtocol.opBattery: return CardProtocol.parseBatteryFrame(payload)
        case CardProtocol.opUsbDisk: return CardProtocol.parseUsbDiskFrame(payload)
        default: return nil
        }
    }

    /// Battery, charging and USB land in the stored record at once. A heartbeat has no charging flag: the last known
    /// value stays. Every frame counts as seen now.
    static func apply(_ existing: CardMeta?, _ frame: CardPush, now: Date) -> CardMeta {
        var m = existing ?? CardMeta()
        m.lastSeen = now
        switch frame {
        case .battery(let percent, let charging):
            m.battery = percent
            if let c = charging { m.charging = c }
            m.batteryAt = now
        case .heartbeat(let battery, _):
            if (1...100).contains(battery) {
                m.battery = battery
                m.batteryAt = now
            }
        case .usb(let on):
            m.usb = on
            m.batteryAt = now
        case .record:
            break
        }
        return m
    }

    /// Whether the visible values differ (so the record is worth writing to disk).
    static func visiblyChanged(_ a: CardMeta?, _ b: CardMeta) -> Bool {
        return a?.battery != b.battery || a?.charging != b.charging || a?.usb != b.usb
    }

    /// The recording state shown on Home; nil when idle or unknown.
    static func recording(previous: LiveRecording?, report: RecordStateReport, now: Date) -> LiveRecording? {
        return recording(previous: previous, state: report.state, durationS: report.durationS, filename: report.filename, now: now)
    }

    static func recording(previous: LiveRecording?, state: RecordState, durationS: Int? = nil, filename: String? = nil,
                          now: Date) -> LiveRecording? {
        switch state {
        case .idle, .unknown:
            return nil
        case .paused:
            return LiveRecording(state: .paused, startedAt: previous?.startedAt, filename: filename ?? previous?.filename)
        case .recording:
            let name = filename ?? previous?.filename
            var start: Date?
            if let d = durationS, d >= 0 {
                start = now.addingTimeInterval(-Double(d))
            } else if let p = previous, p.state == .recording || p.state == .paused {
                start = p.startedAt
            } else if let n = name, let d = RecordingName.date(from: n), d <= now.addingTimeInterval(60),
                      now.timeIntervalSince(d) < Double(RecordingLimit.deviceCapSeconds) {
                start = d
            }
            // A device clock far off the phone's gives a nonsense name; the moment the frame arrived is the honest start.
            return LiveRecording(state: .recording, startedAt: start ?? previous?.startedAt ?? now, filename: name)
        }
    }

    /// The record state byte of a 24 read or a heartbeat: no file name, no duration. A recording already known keeps its start.
    static func recording(previous: LiveRecording?, code: Int, now: Date) -> LiveRecording? {
        let state = RecordState(code: code)
        if state == .recording, previous?.state == .recording { return previous }
        return recording(previous: previous, state: state, now: now)
    }

    /// True when a recording that was running is now over: the card then has a new file and a changed storage.
    static func recordingEnded(previous: LiveRecording?, now: LiveRecording?) -> Bool {
        return previous != nil && now == nil
    }
}

/// A recording the card reports right now. `startedAt` is nil only for a paused recording of unknown start.
struct LiveRecording: Equatable {
    var state: RecordState
    var startedAt: Date?
    var filename: String?
}

/// When the app talks to the card for a status read, without a sync.
enum StatusPolicy {
    static let interval: TimeInterval = 15
    static let storageInterval: TimeInterval = 300
    /// After a failed connect: 15 s, 30 s, 1 min, 2 min, then every 5 min.
    static func connectBackoff(failures: Int) -> TimeInterval {
        let steps: [TimeInterval] = [0, 15, 30, 60, 120, 300]
        return steps[min(max(failures, 0), steps.count - 1)]
    }

    struct Inputs {
        var foreground: Bool
        var hasCard: Bool
        var released: Bool
        var locked: Bool
        var bluetoothReady: Bool
        var leaseFree: Bool
        /// A sync or upload run, an add-device task, a firmware install, pairing, the lock probe, a diagnostics read, a
        /// call being started or stopped, live audio.
        var busy: Bool
        var linkOpen: Bool
        /// The persistent loop keeps the link itself.
        var persistentWanted: Bool
        var stuck: Bool
    }

    enum Action: Equatable {
        case none
        case read
        case connectThenRead
    }

    static func decide(_ i: Inputs, lastConnectAttempt: Date?, failures: Int, now: Date) -> Action {
        guard i.foreground, i.hasCard, !i.released, !i.locked, i.bluetoothReady, i.leaseFree, !i.busy else { return .none }
        if i.linkOpen { return .read }
        guard !i.persistentWanted, !i.stuck else { return .none }
        if let last = lastConnectAttempt, now.timeIntervalSince(last) < connectBackoff(failures: failures) { return .none }
        return .connectThenRead
    }

    static func readDue(last: Date?, now: Date) -> Bool {
        guard let last = last else { return true }
        return now.timeIntervalSince(last) >= interval
    }

    /// E8 after a connection, after a recording ended and then every few minutes; never on every 15 s tick.
    static func shouldReadStorage(lastStorage: Date?, recordingEnded: Bool, afterConnect: Bool, now: Date) -> Bool {
        if recordingEnded || afterConnect { return true }
        guard let last = lastStorage else { return true }
        return now.timeIntervalSince(last) >= storageInterval
    }
}
