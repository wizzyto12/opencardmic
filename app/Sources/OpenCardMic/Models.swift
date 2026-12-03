import Foundation

// MARK: cards

struct PairedCard: Codable, Identifiable, Equatable, Hashable {
    var serial: String
    var name: String
    var peripheralUUID: UUID
    var id: String { return serial }
}

/// Last values read from a card; never live data.
struct StorageSnapshot: Codable, Equatable {
    var info: StorageInfo
    var at: Date
}

struct CardMeta: Codable, Equatable {
    var battery: Int?
    var charging: Bool?
    /// The USB flag of the last 24 read, and when that read was.
    var usb: Bool?
    var batteryAt: Date?
    var firmware: String?
    var lastSeen: Date?
    var storage: StorageSnapshot?
    var cleanupDeleted: Int?
    /// True once the device has answered A3: it has the lock firmware, so a silent A3 is never "no lock".
    var lockCapable: Bool?
    /// The B3 capability bits last reported, and the firmware version they were read on (asked again on a new version).
    var capabilities: UInt8?
    var capabilitiesFirmware: String?
}

struct Candidate: Identifiable, Equatable {
    let serial: String
    let name: String
    let peripheralUUID: UUID
    let rssi: Int
    var id: String { return serial }
}

enum AddPhase: Equatable {
    case scanning
    case candidates([Candidate])
    case connecting
    case noneFound
    case error(String)
}

enum BluetoothStatus: Equatable {
    case notStarted
    case preparing
    case ready
    case off
    case denied
    case unsupported
}

enum HomeState: Equatable {
    case noCard
    case adding(AddPhase)
    case bluetoothOff
    case bluetoothDenied
    case bluetoothUnsupported
    case preparing
    case cardMissing(String)
    case idle
    case syncing
    case released(String)
}

enum RunMode: Equatable {
    case sync
    case uploadsOnly
}

enum CardMatch: Equatable {
    case exact
    case exactNewUUID
    case uuidFallback
    case noMatch

    var isMatch: Bool { return self != .noMatch }
}

enum CardMatcher {
    /// Strips protocol padding (whitespace, control characters, NUL). Returns nil when nothing usable is left
    /// or when a remaining character is not an ASCII letter, digit, "-" or "_".
    static func normalizeSerial(_ raw: String?) -> String? {
        guard let raw = raw else { return nil }
        var scalars = Array(raw.unicodeScalars)
        func isPadding(_ s: Unicode.Scalar) -> Bool {
            return s.value < 0x21 || s.value == 0x7F
        }
        while let f = scalars.first, isPadding(f) { scalars.removeFirst() }
        while let l = scalars.last, isPadding(l) { scalars.removeLast() }
        if scalars.isEmpty { return nil }
        for s in scalars {
            let v = s.value
            let ok = (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
                || v == 0x2D || v == 0x5F
            if !ok { return nil }
        }
        var out = ""
        out.unicodeScalars.append(contentsOf: scalars)
        return out
    }

    /// Exact serial first; the saved peripheral UUID counts only when the advert has no usable serial.
    static func decide(advertSerial: String?, advertID: UUID, paired: PairedCard) -> CardMatch {
        if let serial = normalizeSerial(advertSerial) {
            if serial != paired.serial { return .noMatch }
            return advertID == paired.peripheralUUID ? .exact : .exactNewUUID
        }
        return advertID == paired.peripheralUUID ? .uuidFallback : .noMatch
    }
}

// MARK: recordings

enum RecordingState: Equatable {
    case onServer
    case waiting
    case downloading(Double)
    case pendingUpload
    case uploading
    case uploaded
    case failed(String)

    var label: String {
        switch self {
        case .onServer: return "On server"
        case .waiting: return "Waiting"
        case .downloading(let p): return "Downloading \(Int(p * 100))%"
        case .pendingUpload: return "Waiting to upload"
        case .uploading: return "Uploading"
        case .uploaded: return "Uploaded"
        case .failed(let msg): return "Error: \(msg)"
        }
    }
}

struct RecordingRow: Identifiable, Equatable {
    let cardSerial: String
    let name: String
    let date: Date?
    let durationS: Int
    let size: Int
    var state: RecordingState
    var id: String { return cardSerial + "/" + name }
}

struct TransferProgress: Equatable {
    var fileName: String
    var receivedBytes: Int
    var totalBytes: Int
    var bytesPerSecond: Double
    var etaSeconds: Double?
    var fileIndex: Int
    var fileCount: Int

    var fraction: Double {
        if totalBytes <= 0 { return 0 }
        return min(1, max(0, Double(receivedBytes) / Double(totalBytes)))
    }
}

enum RecordingName {
    /// "YYYYMMDD_HHMMSS[.ext]", Gregorian by default, in the calendar's time zone; nil when malformed or not a real date.
    static var deviceCalendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone.current
        return c
    }

    /// A live recording's name carries a marker after the time: `20261202_103000-live`, `-live2`, `-live3`.
    static func isLive(_ name: String) -> Bool {
        let base = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? name
        return liveBase(base).count != base.count
    }

    /// The `YYYYMMDD_HHMMSS` part with a trailing `-live<digits 0..3>` removed.
    static func liveBase(_ base: String) -> String {
        guard base.count > 15, let r = base.range(of: "-live") else { return base }
        let tail = base[r.upperBound...]
        guard tail.count <= 3, tail.allSatisfy({ $0.isASCII && $0.isNumber }), base.distance(from: base.startIndex, to: r.lowerBound) == 15 else { return base }
        return String(base[..<r.lowerBound])
    }

    static func date(from name: String, calendar: Calendar = RecordingName.deviceCalendar) -> Date? {
        let base = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? name
        let chars = Array(liveBase(base))
        guard chars.count == 15, chars[8] == "_" else { return nil }
        for (i, ch) in chars.enumerated() where i != 8 {
            if !(ch.isASCII && ch.isNumber) { return nil }
        }
        func num(_ from: Int, _ to: Int) -> Int? {
            return Int(String(chars[from..<to]))
        }
        guard let y = num(0, 4), let mo = num(4, 6), let d = num(6, 8),
              let h = num(9, 11), let mi = num(11, 13), let s = num(13, 15) else { return nil }
        var comps = DateComponents()
        comps.calendar = calendar
        comps.timeZone = calendar.timeZone
        comps.year = y
        comps.month = mo
        comps.day = d
        comps.hour = h
        comps.minute = mi
        comps.second = s
        guard let date = calendar.date(from: comps) else { return nil }
        let back = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        if back.year != y || back.month != mo || back.day != d || back.hour != h || back.minute != mi || back.second != s {
            return nil
        }
        return date
    }
}

// MARK: transfer speed / ETA

struct TransferRate {
    var window: Double = 3
    private var anchors: [(t: Double, bytes: Int)] = []
    private var latest: (t: Double, bytes: Int)?

    mutating func reset() {
        anchors = []
        latest = nil
    }

    mutating func add(bytes: Int, at t: Double) {
        if let l = latest, t < l.t { return }
        latest = (t: t, bytes: bytes)
        if let last = anchors.last {
            if t - last.t >= 0.1 {
                anchors.append((t: t, bytes: bytes))
            }
        } else {
            anchors.append((t: t, bytes: bytes))
        }
        while anchors.count > 1 && t - anchors[1].t >= window {
            anchors.removeFirst()
        }
    }

    var bytesPerSecond: Double {
        guard let first = anchors.first, let l = latest else { return 0 }
        let span = l.t - first.t
        if span < 0.25 { return 0 }
        return max(0, Double(l.bytes - first.bytes) / span)
    }

    func eta(remaining: Int) -> Double? {
        let bps = bytesPerSecond
        if bps <= 0 { return nil }
        return Double(max(0, remaining)) / bps
    }
}

enum TransferProgressText {
    /// The fraction to show for the file `name`: the live transfer when it is that file, otherwise the stored fallback.
    static func fraction(_ transfer: TransferProgress?, for name: String, fallback: Double) -> Double {
        guard let t = transfer, t.fileName == name else { return fallback }
        return t.fraction
    }
}
