import Foundation

extension SyncController {
    var awakeForCalls: Bool {
        return BackgroundSyncPolicy.awakeForCalls(callRecordingEnabled: callSettings.enabled,
                                                  keepAliveRunning: silentAudio.isRunning,
                                                  heartbeatArmed: callSettings.method == .deviceHeartbeat && !heartbeatDeclined,
                                                  linkOpen: cachedSession?.isOpen == true)
    }

    /// While call recording is on, a notification stays pending a few minutes ahead and is moved on whenever the app shows it
    /// is alive (a wake, a beat, a phase change, the loop below). A killed app cannot move it, so it fires.
    func deadManTouch(force: Bool = false) {
        if UIFixture.active { return }
        switch deadMan.touch(wanted: callSettings.backgroundServiceActive, force: force, now: Date()) {
        case .none:
            break
        case .schedule:
            Notifier.schedule(id: DeadManSwitch.identifier, title: Copy.Calls.closedTitle, body: Copy.Calls.closedBody,
                              after: DeadManSwitch.delay)
        case .cancel:
            Notifier.remove(id: DeadManSwitch.identifier)
        }
    }

    /// Call recording was switched on or off.
    func updateDeadMan() {
        deadManTouch(force: true)
        if callSettings.backgroundServiceActive {
            startDeadManLoop()
        } else {
            deadManTask?.cancel()
            deadManTask = nil
        }
    }

    /// Launch: the notice of an earlier kill is cleared and the reminder armed again.
    func rearmDeadMan() {
        Notifier.remove(id: DeadManSwitch.identifier)
        deadMan.reset()
        updateDeadMan()
    }

    private func startDeadManLoop() {
        guard deadManTask == nil else { return }
        deadManTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(DeadManSwitch.minSpacing * 1_000_000_000))
                guard let me = self, !Task.isCancelled else { return }
                me.deadManTouch()
            }
        }
    }
}
