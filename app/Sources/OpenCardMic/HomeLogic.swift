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

    /// Device storage is reported in KB; shown with binary units (1 GB = 1024 × 1024 KB).
    static func storageSize(kb: Int) -> String {
        let k = Double(max(0, kb))
        let mb = k / 1024
        let gb = mb / 1024
        if gb >= 1 { return "\(oneDecimal(gb)) GB" }
        if mb >= 1 { return "\(oneDecimal(mb)) MB" }
        return "\(Int(k)) KB"
    }

    /// "41.2 GB free of 58.0 GB"
    static func storageFreeText(_ s: StorageInfo) -> String {
        return "\(storageSize(kb: s.freeKB)) free of \(storageSize(kb: s.totalKB))"
    }

    /// Compact Home line: "58 GB · 71% free"
    static func storageCompact(_ s: StorageInfo) -> String {
        let gb = Double(s.totalKB) / 1024 / 1024
        let total = gb >= 1 ? "\(Int(gb.rounded())) GB" : storageSize(kb: s.totalKB)
        return "\(total) · \(Int((s.freeFraction * 100).rounded(.down)))% free"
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

    private static let spokenDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMMM d, yyyy 'at' HH:mm"
        return f
    }()

    static func spokenDate(_ date: Date) -> String {
        return spokenDateFormatter.string(from: date)
    }

    static func spokenSize(_ bytes: Int) -> String {
        let units = ["bytes", "kilobytes", "megabytes", "gigabytes", "terabytes"]
        var v = Double(max(0, bytes))
        var i = 0
        while v >= 1000 && i < units.count - 1 {
            v /= 1000
            i += 1
        }
        if i == 0 { return Int(v) == 1 ? "1 byte" : "\(Int(v)) bytes" }
        return "\(oneDecimal(v)) \(units[i])"
    }
}

enum IdleHeadline: Equatable {
    case someFailed
    case waitingToUpload
    case upToDate
    case didntFinish
    case ready
    case stopped
    case syncPaused

    var text: String {
        switch self {
        case .someFailed: return "Some recordings couldn't be transferred"
        case .waitingToUpload: return "Recordings waiting to upload"
        case .upToDate: return "Everything is up to date"
        case .didntFinish: return "Sync didn't finish"
        case .ready: return "Ready to sync"
        case .stopped: return "Stopped"
        case .syncPaused: return "Sync paused"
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
                             hasLastSync: Bool,
                             stopped: Bool = false,
                             syncPaused: Bool = false) -> IdleHeadline {
        if stopped { return .stopped }
        if syncPaused { return .syncPaused }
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

    static func stopLabel(_ state: StopState) -> String {
        return state == .stopping ? "Stopping…" : "Stop Sync"
    }

    static let stoppedDetail = "Completed recordings were kept."
    static let autoPausedDetail = "Automatic sync is paused. Turn it on in Settings."
    static let releasedTitle = "Device released"
    static let releasedLine = "The app won't connect to this device, so other apps can use it."

    static func resolveHomeState(addPhase: AddPhase?,
                                 bluetooth: BluetoothStatus,
                                 selectedCard: PairedCard?,
                                 selectedReleased: Bool,
                                 runMode: RunMode?,
                                 cardMissing: Bool) -> HomeState {
        if let phase = addPhase { return .adding(phase) }
        switch bluetooth {
        case .off: return .bluetoothOff
        case .denied: return .bluetoothDenied
        case .unsupported: return .bluetoothUnsupported
        default: break
        }
        guard let card = selectedCard else { return .noCard }
        if selectedReleased && runMode != .sync { return .released(card.name) }
        if bluetooth == .preparing || bluetooth == .notStarted { return .preparing }
        if runMode == .sync { return .syncing }
        if cardMissing { return .cardMissing(card.name) }
        return .idle
    }

    /// Automatic, timer, foreground and Bluetooth-restore syncs skip a released device.
    static func mayAutoSync(autoSync: Bool, selectedReleased: Bool, hasCard: Bool) -> Bool {
        return autoSync && hasCard && !selectedReleased
    }
}

struct RunSummary: Equatable {
    var text: String
    var ok: Bool

    static func make(sync: Bool,
                     stopped: Bool,
                     cardFound: Bool,
                     bleSkipped: Bool,
                     bleError: String?,
                     downloaded: Int,
                     failed: Int,
                     uploaded: Int,
                     uploadFail: Int,
                     pending: Int,
                     serverStatus: ServerStatus) -> RunSummary {
        if stopped {
            var parts = ["Stopped", "downloaded \(downloaded)", "uploaded \(uploaded)"]
            if pending > 0 { parts.append("\(pending) pending") }
            return RunSummary(text: parts.joined(separator: ", "), ok: false)
        }
        var parts: [String] = []
        if sync {
            if !cardFound { parts.append("device not found") }
            if let e = bleError { parts.append("BLE error: \(e)") }
            parts.append("downloaded \(downloaded)")
            if failed > 0 { parts.append("failed \(failed)") }
        }
        parts.append("uploaded \(uploaded)")
        if uploadFail > 0 { parts.append("upload failures \(uploadFail)") }
        if pending > 0 { parts.append("\(pending) pending") }
        switch serverStatus {
        case .unauthorized: parts.append("wrong server key")
        case .unreachable: parts.append("server unavailable")
        case .notConfigured: parts.append("no server")
        default: break
        }
        let ok = sync
            ? (cardFound && !bleSkipped && bleError == nil && failed == 0 && uploadFail == 0 && pending == 0)
            : (uploadFail == 0 && pending == 0)
        return RunSummary(text: parts.joined(separator: ", "), ok: ok)
    }
}

enum ServerListFreshness: Equatable {
    case current
    case savedAt(Date)
    case saved
}

enum ListFooter: Equatable {
    case none
    case loadingServer
    case serverFailed
    case loadingMore
    case moreFailed
    case empty
}

struct ServerListNote: Equatable {
    let text: String
    let retry: Bool
}

extension HomeLogic {
    static let recordingsTitle = "Recordings"
    static let loadMoreWindow = 10

    static func deviceCheckedCaption(rows: [UnifiedRow], checkedAt: Date?, now: Date) -> String? {
        guard rows.contains(where: { $0.onDevice }) else { return nil }
        guard let date = checkedAt else { return "Device checked earlier" }
        return "Device checked \(Fmt.relative(date, now: now))"
    }

    static func serverListNote(_ s: ServerListStatus, configured: Bool, now: Date) -> ServerListNote? {
        guard configured, s.hasCache else { return nil }
        if s.lastRefreshFailed {
            if let at = s.fetchedAt {
                return ServerListNote(text: "Couldn't refresh server recordings. Last updated \(Fmt.relative(at, now: now)).", retry: true)
            }
            return ServerListNote(text: "Couldn't refresh server recordings. Showing saved recordings.", retry: true)
        }
        if s.loadingFirst {
            if let at = s.fetchedAt {
                return ServerListNote(text: "Server list last updated \(Fmt.relative(at, now: now)).", retry: false)
            }
            return ServerListNote(text: "Showing saved server recordings.", retry: false)
        }
        return nil
    }

    static func listFooter(_ s: ServerListStatus, configured: Bool, rowCount: Int, noteShown: Bool) -> ListFooter {
        if configured {
            if !s.hasCache {
                return s.lastRefreshFailed && !s.loadingFirst ? .serverFailed : .loadingServer
            }
            if !s.lastRefreshFailed {
                if s.loadMoreFailed { return .moreFailed }
                if s.loadingMore { return .loadingMore }
            }
        }
        if rowCount == 0 && !noteShown { return .empty }
        return .none
    }

    static func freshness(_ s: ServerListStatus, configured: Bool) -> ServerListFreshness {
        guard configured, s.hasCache, s.loadingFirst || s.lastRefreshFailed else { return .current }
        if let at = s.fetchedAt { return .savedAt(at) }
        return .saved
    }

    static func shouldLoadMore(index: Int, count: Int, _ s: ServerListStatus) -> Bool {
        guard s.hasMore, !s.loadingFirst, !s.loadingMore, !s.loadMoreFailed else { return false }
        return index >= count - loadMoreWindow
    }

    static func playActionName(_ phase: RowPlayback) -> String {
        switch phase {
        case .idle, .paused: return "Play recording"
        case .playing: return "Pause playback"
        case .loading: return "Cancel loading"
        case .failed: return "Retry playback"
        }
    }

    static let legendAccessibility = "Locations: Device, iPhone, Server. Icons show confirmed copies. Device copies reflect the last check."

    static func recordingAccessibility(row: UnifiedRow,
                                       playback: RowPlayback,
                                       fraction: Double,
                                       deviceCheckedAt: Date?,
                                       freshness: ServerListFreshness,
                                       now: Date) -> String {
        var parts: [String] = []
        let title = row.date.map { Fmt.spokenDate($0) } ?? row.name
        parts.append("\(title).")
        parts.append("Duration: \(Fmt.spokenDuration(row.durationS)).")
        parts.append("Size: \(Fmt.spokenSize(row.size)).")

        if row.onDevice {
            if let at = deviceCheckedAt {
                parts.append("On device at last check, \(Fmt.relative(at, now: now)).")
            } else {
                parts.append("On device at last check.")
            }
        }
        if row.onPhone {
            switch row.transfer {
            case .uploading, .queuedUpload: parts.append("On iPhone.")
            default: parts.append("On iPhone, waiting to upload.")
            }
        }
        if row.onServer {
            switch freshness {
            case .current: parts.append("On server.")
            case .savedAt(let at): parts.append("On server. Server list last updated \(Fmt.relative(at, now: now)).")
            case .saved: parts.append("On server. Showing saved server recordings.")
            }
        }
        if !row.onDevice && !row.onPhone && !row.onServer {
            parts.append("Location not confirmed.")
        }

        switch row.transfer {
        case .none: break
        case .queuedDownload: parts.append("Waiting to download from device this sync.")
        case .downloading(let p): parts.append("Downloading from device, \(Fmt.percent(p)) percent.")
        case .queuedUpload: parts.append("Waiting to upload to server.")
        case .uploading: parts.append("Uploading to server.")
        }

        if row.playable {
            switch playback {
            case .idle: parts.append("Ready to play.")
            case .loading: parts.append("Loading audio.")
            case .failed: parts.append("Playback failed.")
            case .playing, .paused:
                let total = max(0, row.durationS)
                let elapsed = min(total, max(0, Int((fraction.isFinite ? fraction : 0) * Double(total))))
                let word = playback == .playing ? "Playing" : "Paused"
                parts.append("\(word), \(Fmt.spokenDuration(elapsed)) of \(Fmt.spokenDuration(total)).")
            }
        } else {
            parts.append("Playback unavailable.")
        }

        if let message = row.failure {
            parts.append("Transfer error: \(message).")
        }
        return parts.joined(separator: " ")
    }
}
