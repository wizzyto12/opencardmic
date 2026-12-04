import AVFoundation
import Foundation
import UIKit

enum AudioFetchError: Error {
    case unavailable
}

enum AudioFetcher {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 180
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private static let originGuard = OriginGuard()

    static var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Playback", isDirectory: true)
    }

    /// The server converts the raw file to CAF on the first request, so the first byte can take a while.
    static func download(config: ServerConfig, name: String, to destination: URL) async throws {
        guard let url = InlinePlaybackRules.audioURL(base: config.url, name: name) else { throw AudioFetchError.unavailable }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        let (tmp, resp) = try await session.download(for: req, delegate: originGuard)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let http = resp as? HTTPURLResponse, InlinePlaybackRules.isSuccess(status: http.statusCode) else {
            throw AudioFetchError.unavailable
        }
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: tmp, to: destination)
    }

    static func trimCache(keeping current: String) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let urls = try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: keys) else { return }
        let files = urls.map { (name: $0.lastPathComponent,
                                modified: (try? $0.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast) }
        for name in InlinePlaybackRules.cacheRemovals(files) where name != current {
            try? fm.removeItem(at: cacheDirectory.appendingPathComponent(name))
        }
    }
}

@MainActor
final class PlaybackProgressModel: ObservableObject {
    @Published var fraction: Double = 0
}

@MainActor
final class InlinePlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    /// Phase and current row. The 250 ms progress ticks do NOT publish through this (rows observing the player stay
    /// quiet); the fraction is mirrored to `progress`, which only the active row's progress line observes.
    private(set) var state = InlinePlaybackState() {
        willSet { if !quietUpdate { objectWillChange.send() } }
        didSet { if progress.fraction != state.fraction { progress.fraction = state.fraction } }
    }
    let progress = PlaybackProgressModel()
    private var quietUpdate = false
    var keepAliveRunning: () -> Bool = { false }

    private var player: AVAudioPlayer?
    private var loadTask: Task<Void, Never>?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    override init() {
        super.init()
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor in self?.interruption(raw) }
        })
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.stop() }
        })
    }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    func tap(_ key: String, name: String, config: ServerConfig?) {
        let command = state.tap(key)
        switch command {
        case .load(let k):
            stopAudio()
            guard let config = config else {
                state.failed(k)
                return
            }
            load(key: k, name: name, config: config)
        case .cancelLoad:
            loadTask?.cancel()
            loadTask = nil
            releaseSession()
        case .pause:
            player?.pause()
            stopTimer()
        case .resume:
            if activateSession() {
                player?.play()
                startTimer()
            } else {
                state.failed(key)
                stopAudio()
            }
        }
    }

    func stop() {
        loadTask?.cancel()
        loadTask = nil
        stopAudio()
        state.reset()
        releaseSession()
    }

    private func load(key: String, name: String, config: ServerConfig) {
        loadTask?.cancel()
        loadTask = Task { [self] in
            guard let file = InlinePlaybackRules.cacheFileName(for: name) else {
                state.failed(key)
                return
            }
            let dest = AudioFetcher.cacheDirectory.appendingPathComponent(file)
            do {
                if !FileManager.default.fileExists(atPath: dest.path) {
                    try await AudioFetcher.download(config: config, name: name, to: dest)
                } else {
                    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dest.path)
                }
                try Task.checkCancellation()
                guard let p = try? AVAudioPlayer(contentsOf: dest), p.prepareToPlay() else {
                    try? FileManager.default.removeItem(at: dest)
                    state.failed(key)
                    return
                }
                p.delegate = self
                guard activateSession(), p.play() else {
                    state.failed(key)
                    releaseSession()
                    return
                }
                player = p
                state.loaded(key)
                startTimer()
                AudioFetcher.trimCache(keeping: file)
            } catch is CancellationError {
            } catch {
                if isCancellationError(error) { return }
                state.failed(key)
            }
        }
    }

    private func activateSession() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            if session.category != .playback {
                try session.setCategory(.playback, mode: .default)
            }
            try session.setActive(true)
            return true
        } catch {
            return false
        }
    }

    private func releaseSession() {
        if keepAliveRunning() { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func stopAudio() {
        stopTimer()
        player?.stop()
        player = nil
    }

    private func startTimer() {
        stopTimer()
        publishProgress()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.publishProgress() }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func publishProgress() {
        guard let p = player else { return }
        quietUpdate = true
        state.progress(position: p.currentTime, duration: p.duration)
        quietUpdate = false
    }

    private func interruption(_ raw: UInt?) {
        guard player != nil, raw == AVAudioSession.InterruptionType.began.rawValue else { return }
        stopTimer()
        state.interrupted()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.stopAudio()
            self.state.finished()
            self.releaseSession()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in
            guard let name = self.state.current else { return }
            self.stopAudio()
            self.state.failed(name)
            self.releaseSession()
        }
    }
}
