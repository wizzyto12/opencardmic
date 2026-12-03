import Foundation

/// Which low-battery alerts of one device have already been shown. Kept per serial, so a relaunch doesn't repeat them.
struct BatteryAlertState: Codable, Equatable {
    var firedBelow20 = false
    var firedBelow10 = false
}

struct LowBatteryAlert: Equatable {
    var level: Int
    var urgent: Bool
}

enum LowBatteryPolicy {
    static let warnBelow = 20
    static let urgentBelow = 10
    /// A threshold is armed again only after the battery has been back above this (charging).
    static let rearmAbove = 25

    /// 0 is what a device reports when it has no reading; above 100 is not a percentage.
    static func plausible(_ level: Int) -> Bool { return level >= 1 && level <= 100 }

    /// `charging` and `usb` readings never alert: a charging device is not about to die. Returns the new state and the
    /// alert to show, if any. The 20 % alert fires once, the 10 % alert once more; a first reading already under 10 %
    /// fires only the urgent one.
    static func evaluate(_ state: BatteryAlertState, level: Int, charging: Bool, usb: Bool) -> (BatteryAlertState, LowBatteryAlert?) {
        guard plausible(level) else { return (state, nil) }
        var s = state
        if level > rearmAbove {
            s.firedBelow20 = false
            s.firedBelow10 = false
            return (s, nil)
        }
        if charging || usb { return (s, nil) }
        if level < urgentBelow, !s.firedBelow10 {
            s.firedBelow10 = true
            s.firedBelow20 = true
            return (s, LowBatteryAlert(level: level, urgent: true))
        }
        if level < warnBelow, level >= urgentBelow, !s.firedBelow20 {
            s.firedBelow20 = true
            return (s, LowBatteryAlert(level: level, urgent: false))
        }
        return (s, nil)
    }

    static func title(_ a: LowBatteryAlert) -> String { return Copy.LowBattery.title }
    static func body(_ a: LowBatteryAlert) -> String {
        return a.urgent ? Copy.LowBattery.urgentBody(a.level) : Copy.LowBattery.body(a.level)
    }
}

/// The per-serial states as stored.
struct BatteryAlertStore: Codable, Equatable {
    var states: [String: BatteryAlertState] = [:]

    func state(_ serial: String) -> BatteryAlertState { return states[serial] ?? BatteryAlertState() }
}

/// A heartbeat frame has no charging flag. The last full read (24) says whether the device was on a charger; a recent
/// "charging" answer holds for the beats that follow.
struct ChargeMemory {
    static let validFor: TimeInterval = 15 * 60
    private var last: (charging: Bool, at: Date)?

    mutating func note(charging: Bool, at: Date) { last = (charging, at) }
    func chargingNow(at: Date) -> Bool {
        guard let l = last, at.timeIntervalSince(l.at) < ChargeMemory.validFor else { return false }
        return l.charging
    }
}

enum BatteryPollPolicy {
    static let interval: TimeInterval = 300

    /// Poll the device battery every 5 minutes only while the silent-audio keep-alive is what keeps the app running
    /// (otherwise the app isn't awake to do it), the alerts are on, the link is open and nothing else uses it.
    static func shouldPoll(callRecording: Bool, method: CallDetectionMethod, alertsOn: Bool, linkOpen: Bool, leaseFree: Bool,
                           firmwareBusy: Bool, limited: Bool, callActive: Bool) -> Bool {
        return callRecording && method == .backgroundAudio && alertsOn && linkOpen && leaseFree
            && !firmwareBusy && !limited && !callActive
    }
}

/// "Charging" / "On USB" next to the battery. It comes from the last 24 read; a heartbeat carries no charging flag, so the
/// value is shown only while it is recent (the same 15-minute rule as the low-battery logic).
struct ChargeIndicator: Equatable {
    var charging: Bool
    var usb: Bool

    static func make(charging: Bool?, usb: Bool?, at: Date?, now: Date) -> ChargeIndicator? {
        guard let at = at, now.timeIntervalSince(at) < ChargeMemory.validFor, now >= at.addingTimeInterval(-5) else { return nil }
        let c = charging == true, u = usb == true
        return (c || u) ? ChargeIndicator(charging: c, usb: u) : nil
    }

    var text: String {
        switch (charging, usb) {
        case (true, true): return Copy.Charge.chargingOnUSB
        case (true, false): return Copy.Charge.charging
        default: return Copy.Charge.onUSB
        }
    }

    /// What is written next to the battery: charging is shown by the green glyph alone; only a USB connection has a word.
    var visibleText: String? { return usb ? Copy.Charge.onUSB : nil }

    /// Spoken, because the glyph is hidden from VoiceOver.
    var spokenText: String { return text.lowercased() }

    var symbol: String { return charging ? "battery.100.bolt" : "battery.100" }
    static let plainSymbol = "battery.100"
}
