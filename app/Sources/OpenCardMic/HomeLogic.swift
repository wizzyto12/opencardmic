import Foundation

enum Fmt {
    private static func pad2(_ n: Int) -> String {
        return n < 10 ? "0\(n)" : "\(n)"
    }

    static func duration(_ seconds: Int) -> String {
        let s = max(0, seconds)
        let h = s / 3600
        let m = (s % 3600) / 60
        let sec = s % 60
        if h > 0 { return "\(h):\(pad2(m)):\(pad2(sec))" }
        return "\(m):\(pad2(sec))"
    }

    static func spokenDuration(_ seconds: Int) -> String {
        let s = max(0, seconds)
        let h = s / 3600
        let m = (s % 3600) / 60
        let sec = s % 60
        var parts: [String] = []
        if h > 0 { parts.append(h == 1 ? "1 hour" : "\(h) hours") }
        if m > 0 { parts.append(m == 1 ? "1 minute" : "\(m) minutes") }
        if sec > 0 || parts.isEmpty { parts.append(sec == 1 ? "1 second" : "\(sec) seconds") }
        return parts.joined(separator: " ")
    }

    private static func oneDecimal(_ v: Double) -> String {
        let t = (v * 10).rounded() / 10
        if t == t.rounded() { return String(Int(t)) }
        return String(format: "%.1f", t)
    }

    static func size(_ bytes: Int) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var v = Double(max(0, bytes))
        var i = 0
        while v >= 1000 && i < units.count - 1 {
            v /= 1000
            i += 1
        }
        if i == 0 { return "\(Int(v)) B" }
        return "\(oneDecimal(v)) \(units[i])"
    }

    static func speed(_ bytesPerSecond: Double) -> String? {
        if !bytesPerSecond.isFinite || bytesPerSecond <= 0 { return nil }
        if bytesPerSecond < 1000 { return "\(Int(bytesPerSecond)) B/s" }
        if bytesPerSecond < 1_000_000 { return "\(Int((bytesPerSecond / 1000).rounded())) KB/s" }
        return "\(oneDecimal(bytesPerSecond / 1_000_000)) MB/s"
    }

    static func eta(_ seconds: Double?) -> String? {
        guard let s = seconds, s.isFinite, s >= 0 else { return nil }
        let n = Int(s.rounded(.up))
        if n == 0 { return nil }
        if n < 60 { return "About \(n) sec left" }
        if n < 3600 { return "About \((n + 59) / 60) min left" }
        return "About \((n + 3599) / 3600) hr left"
    }

    static func percent(_ fraction: Double) -> Int {
        if !fraction.isFinite { return 0 }
        return Int((min(1, max(0, fraction)) * 100).rounded(.down))
    }

    private static let rowDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d, HH:mm"
        return f
    }()

    static func rowDate(_ date: Date) -> String {
        return rowDateFormatter.string(from: date)
    }
}

enum IdleHeadline: Equatable {
    case someFailed
    case waitingToUpload
    case upToDate
    case didntFinish
    case ready

    var text: String {
        switch self {
        case .someFailed: return "Some recordings couldn't be transferred"
        case .waitingToUpload: return "Recordings waiting to upload"
        case .upToDate: return "Everything is up to date"
        case .didntFinish: return "Sync didn't finish"
        case .ready: return "Ready to sync"
        }
    }
}

enum BannerKind: Equatable {
    case connectServer
    case wrongKey
    case waiting(Int)
    case unavailable
    case checking
}

enum HomeLogic {
    static func idleHeadline(states: [RecordingState],
                             pending: Int,
                             lastSyncOK: Bool,
                             serverOK: Bool,
                             hasLastSync: Bool) -> IdleHeadline {
        for s in states {
            if case .failed = s { return .someFailed }
        }
        if pending > 0 { return .waitingToUpload }
        if lastSyncOK && serverOK && !states.isEmpty && states.allSatisfy({ isDone($0) }) {
            return .upToDate
        }
        if hasLastSync && !lastSyncOK { return .didntFinish }
        return .ready
    }

    static func isDone(_ state: RecordingState) -> Bool {
        switch state {
        case .onServer, .uploaded: return true
        default: return false
        }
    }

    static func recordingsCaption(states: [RecordingState], running: Bool) -> String {
        if running {
            var unfinished = 0
            for s in states {
                switch s {
                case .waiting, .downloading, .pendingUpload, .uploading: unfinished += 1
                default: break
                }
            }
            if unfinished > 0 { return "\(unfinished) uploading" }
        }
        return "\(states.filter { isDone($0) }.count) uploaded"
    }

    static func banner(status: ServerStatus, pending: Int, running: Bool) -> BannerKind? {
        switch status {
        case .notConfigured:
            return .connectServer
        case .unauthorized:
            return .wrongKey
        case .unreachable:
            return pending > 0 ? .waiting(pending) : .unavailable
        case .checking:
            return pending > 0 ? .checking : nil
        case .ok:
            return (pending > 0 && !running) ? .waiting(pending) : nil
        }
    }

    static func waitingText(_ count: Int) -> String {
        return count == 1 ? "1 recording waiting to upload" : "\(count) recordings waiting to upload"
    }

    static func stateAccessibility(_ state: RecordingState) -> String {
        switch state {
        case .onServer: return "On server"
        case .uploaded: return "Uploaded to server"
        case .waiting: return "Waiting to download"
        case .downloading(let p): return "Downloading, \(Fmt.percent(p)) percent"
        case .pendingUpload: return "Waiting to upload"
        case .uploading: return "Uploading to server"
        case .failed(let message): return "Error: \(message)"
        }
    }
}
