import Foundation

enum RowPlayback: Equatable {
    case idle
    case loading
    case playing
    case paused
    case failed
}

enum PlaybackCommand: Equatable {
    case load(String)
    case cancelLoad
    case pause
    case resume
}

struct InlinePlaybackState: Equatable {
    private(set) var current: String?
    private(set) var phase: RowPlayback = .idle
    private(set) var fraction: Double = 0

    func phase(for name: String) -> RowPlayback {
        return current == name ? phase : .idle
    }

    func fraction(for name: String) -> Double {
        return current == name ? fraction : 0
    }

    mutating func tap(_ name: String) -> PlaybackCommand {
        if current == name {
            switch phase {
            case .loading:
                reset()
                return .cancelLoad
            case .playing:
                phase = .paused
                return .pause
            case .paused:
                phase = .playing
                return .resume
            case .failed, .idle:
                break
            }
        }
        current = name
        phase = .loading
        fraction = 0
        return .load(name)
    }

    mutating func loaded(_ name: String) {
        guard current == name, phase == .loading else { return }
        phase = .playing
    }

    mutating func failed(_ name: String) {
        guard current == name, phase == .loading || phase == .playing else { return }
        phase = .failed
        fraction = 0
    }

    mutating func finished() {
        reset()
    }

    mutating func interrupted() {
        if phase == .playing { phase = .paused }
    }

    mutating func reset() {
        current = nil
        phase = .idle
        fraction = 0
    }

    mutating func progress(position: Double, duration: Double) {
        guard phase == .playing || phase == .paused else { return }
        fraction = PlaybackMath.fraction(position: position, duration: duration)
    }
}

enum PlaybackMath {
    static func fraction(position: Double, duration: Double) -> Double {
        guard position.isFinite, duration.isFinite, duration > 0 else { return 0 }
        return min(1, max(0, position / duration))
    }
}

enum InlinePlaybackRules {
    static let cacheKeep = 3

    static func isPlayable(state: RecordingState, name: String) -> Bool {
        return HomeLogic.isDone(state) && cacheFileName(for: name) != nil
    }

    static func audioURL(base: String, name: String) -> URL? {
        guard cacheFileName(for: name) != nil else { return nil }
        return ServerEndpoint.url(base: base, segments: ["v1", "phone", "recordings", "by-name", name, "audio"])
    }

    /// `YYYYMMDD_HHMMSS.asr` only, matching the server's upload names; the cache name swaps the extension.
    static func cacheFileName(for name: String) -> String? {
        return cacheFileName(for: name, date: RecordingName.date(from: name))
    }

    /// Same as `cacheFileName(for:)` with the name's date already parsed (`RecordingName.date(from:)`).
    static func cacheFileName(for name: String, date: Date?) -> String? {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[1] == "asr", date != nil else { return nil }
        return String(parts[0]) + ".caf"
    }

    static func cacheRemovals(_ files: [(name: String, modified: Date)], keep: Int = cacheKeep) -> [String] {
        let newestFirst = files.sorted { $0.modified != $1.modified ? $0.modified > $1.modified : $0.name > $1.name }
        return newestFirst.dropFirst(max(0, keep)).map { $0.name }
    }

    static func isSuccess(status: Int) -> Bool {
        return status == 200
    }
}
