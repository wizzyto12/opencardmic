import Foundation
import AVFoundation

/// Experimental keep-alive: a looping silent buffer (generated in code) on the playback category, mixed with
/// other audio. It is restarted after an interruption (such as a phone call) ends.
@MainActor
final class SilentAudioKeeper {
    private var player: AVAudioPlayer?
    private var observer: NSObjectProtocol?
    var onLog: ((String) -> Void)?

    var isRunning: Bool { return player != nil }

    func start() {
        if player != nil { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let p = try AVAudioPlayer(data: SilentWAV.make())
            p.numberOfLoops = -1
            p.prepareToPlay()
            p.play()
            player = p
        } catch {
            onLog?("Keep-alive audio failed: \(error.localizedDescription)")
            return
        }
        observer = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                                          object: nil,
                                                          queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor in
                self?.interruption(raw)
            }
        }
        onLog?("Keep-alive audio started")
    }

    func stop() {
        guard let p = player else { return }
        p.stop()
        player = nil
        if let o = observer {
            NotificationCenter.default.removeObserver(o)
            observer = nil
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        onLog?("Keep-alive audio stopped")
    }

    private func interruption(_ raw: UInt?) {
        if player != nil, raw == AVAudioSession.InterruptionType.began.rawValue {
            onLog?("Keep-alive audio interrupted")
        }
        guard player != nil, let raw = raw, raw == AVAudioSession.InterruptionType.ended.rawValue else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            player?.play()
            onLog?("Keep-alive audio resumed after an interruption")
        } catch {
            onLog?("Keep-alive audio couldn't resume: \(error.localizedDescription)")
        }
    }
}
