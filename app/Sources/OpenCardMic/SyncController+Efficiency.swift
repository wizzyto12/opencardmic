import Foundation
import UIKit

extension SyncController {
    /// The hourly timer: one sync attempt in any app state, the daily firmware check in the background, the meter.
    func safetyNetTick() {
        log("Safety-net check")
        autoSyncNow()
        if appPhase == .background { checkFirmware(.daily) }
        meterTick()
    }

    /// A connection to the card opened (the persistent link or the foreground status link): one reconcile run, unless a run
    /// has just ended.
    func linkConnected() {
        guard autoSync, !UIFixture.active else { return }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self?.reconcileNow()
        }
    }

    private func reconcileNow() {
        guard SyncSchedule.reconcileDue(lastSyncEnd: lastSync, now: Date()) else { return }
        log("Reconciling after the connection")
        autoSyncNow()
    }

    func startNetworkWatcher() {
        guard networkWatcher == nil, !UIFixture.active else { return }
        let watcher = NetworkWatcher()
        watcher.onChange = { [weak self] satisfied in self?.networkChanged(satisfied: satisfied) }
        watcher.start()
        networkWatcher = watcher
    }

    private func networkChanged(satisfied: Bool) {
        let waiting = pendingUploadCount > 0
        guard networkRetry.update(satisfied: satisfied, uploadsWaiting: waiting, at: Date()) else { return }
        log("Network is back; retrying \(pendingUploadCount) waiting upload(s)")
        retryUploads()
    }

    /// The hourly lines: the heartbeat summary and the energy meter. On return to the foreground the meter line is written
    /// at once (at most once a minute).
    func meterTick(foregroundReturn: Bool = false) {
        let now = Date()
        meter.tick(at: now, background: appPhase == .background, keepAlive: silentAudio.isRunning)
        if foregroundReturn || beatSummary.due(at: now), let line = beatSummary.line(at: now) { log(line) }
        guard meter.due(at: now, foregroundReturn: foregroundReturn) else { return }
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        let level = device.batteryLevel
        let charging = device.batteryState == .charging || device.batteryState == .full
        let method = callSettings.enabled
            ? (callSettings.method == .deviceHeartbeat ? "heartbeat \(callSettings.heartbeatSeconds) s" : callSettings.method.title)
            : "call recording off"
        log(meter.line(at: now, phoneBattery: level < 0 ? nil : Int((level * 100).rounded()), phoneCharging: charging,
                       cardBattery: selectedMeta?.battery, method: method))
    }
}
