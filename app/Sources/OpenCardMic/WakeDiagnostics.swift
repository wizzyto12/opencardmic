import Foundation
import UIKit

/// Wake-window diagnostic: on every background BLE wake it logs the application state and `backgroundTimeRemaining`,
/// runs a 1-second ticker while the app is in the background and writes one summary line per window. With "Extend wake"
/// on, each wake also asks for a background task to see how much extra time iOS grants.
@MainActor
final class WakeDiagnostics {
    var onLog: ((String) -> Void)?
    var extendWake = false
    static var remaining: Double { return UIApplication.shared.backgroundTimeRemaining }
    private var tracker = WakeTracker()
    private var timer: Timer?
    private var bgTask = UIBackgroundTaskIdentifier.invalid
    private var tickLogged = 0

    static var currentStateName: String { return stateName(UIApplication.shared.applicationState) }

    static func stateName(_ s: UIApplication.State) -> String {
        switch s {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }

    /// Any wake of the app by the device (a heartbeat frame or another characteristic update).
    func wake(source: String) {
        let app = UIApplication.shared
        guard app.applicationState != .active else { return }
        let now = Date()
        let remaining = app.backgroundTimeRemaining
        if let previous = tracker.wake(at: now, source: source, state: Self.stateName(app.applicationState),
                                       remaining: remaining, extended: extendWake) {
            onLog?(previous)
        }
        if app.applicationState != .active { startTicker() }
        if extendWake, bgTask == .invalid {
            bgTask = app.beginBackgroundTask(withName: "opencardmic.wake") { [weak self] in
                Task { @MainActor in
                    self?.onLog?("Wake extension expired (remaining \(String(format: "%.1f", UIApplication.shared.backgroundTimeRemaining)) s)")
                    self?.endTask()
                }
            }
            onLog?("Wake extension granted, remaining \(String(format: "%.1f", app.backgroundTimeRemaining)) s")
        }
    }

    func noteCallEvent() { tracker.callEvent() }

    /// The app is in the foreground again: write the window that just ended.
    func foreground() {
        stopTicker()
        endTask()
        if let line = tracker.closeWindow() { onLog?(line) }
    }

    private func startTicker() {
        guard timer == nil else { return }
        tickLogged = 0
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func stopTicker() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        let remaining = UIApplication.shared.backgroundTimeRemaining
        tracker.tick(at: Date(), remaining: remaining)
        if tickLogged < 20 {
            tickLogged += 1
            onLog?("Alive tick \(tickLogged), remaining \(remaining > 1e6 ? "unlimited" : String(format: "%.1f s", remaining))")
        }
        if UIApplication.shared.applicationState == .active { foreground() }
    }

    private func endTask() {
        guard bgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTask)
        bgTask = .invalid
    }
}
