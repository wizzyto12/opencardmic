import Foundation
import CoreBluetooth
import UIKit

// Call recording, persistent connection, Diagnostics and delete-after-backup. All decisions live in the
// Foundation-only types (CallRecordingMachine, CleanupPolicy, RecordControl); this file only wires them to
// the device session, the server and the settings.

enum DiagnosticAction {
    case startTest
    case stop
    case readState
}

extension SyncController {
    // MARK: settings

    func loadFeatureSettings() {
        let d = defaults
        var call = CallRecordingSettings()
        call.enabled = d.bool(forKey: "call.enabled")
        if d.object(forKey: "call.hours") != nil { call.hours = d.integer(forKey: "call.hours") }
        if let n = d.object(forKey: "call.notify") as? Bool { call.notify = n }
        // Record-calls and keep-running were two settings and are now one: it is on only if recording was on, and the
        // keep-alive follows it. The old key is dropped.
        d.removeObject(forKey: "call.keepAlive")
        call.normalize()
        callSettings = call
        hapticsEnabled = d.object(forKey: "haptics.record") as? Bool ?? true
        appHapticsEnabled = d.object(forKey: "haptics.app") as? Bool ?? true
        lowBatteryAlerts = d.object(forKey: "battery.alerts") as? Bool ?? true
        lastE6Sent = RestartGuard.decode(d.dictionary(forKey: "firmware.e6At") as? [String: Double])
        // Live audio is unavailable until realtime mode is verified on hardware: whatever was stored is switched off.
        liveAudioEnabled = LiveAudio.available && (d.object(forKey: "live.enabled") as? Bool ?? false)
        if !LiveAudio.available { d.removeObject(forKey: "live.enabled") }
        extendWake = d.bool(forKey: "diag.extendWake")
        wakeDiagnostics.extendWake = extendWake
        if let data = d.data(forKey: "battery.alertState"), let st = try? JSONDecoder().decode(BatteryAlertStore.self, from: data) {
            batteryAlertStore = st
        }
        if let raw = d.string(forKey: "call.method"), let m = CallDetectionMethod(rawValue: raw) { callSettings.method = m }
        if d.object(forKey: "call.heartbeatSeconds") != nil { callSettings.heartbeatSeconds = d.integer(forKey: "call.heartbeatSeconds") }
        callSettings.normalize()
        var c = CleanupSettings()
        c.enabled = d.bool(forKey: "cleanup.enabled")
        // "Wait until downloaded by a computer" no longer exists; drop the stored flag so it can never block cleanup.
        d.removeObject(forKey: "cleanup.requireConsumer")
        cleanup = c
        if let data = d.data(forKey: "call.app"),
           let app = try? JSONDecoder().decode(AppRecording.self, from: data) {
            callMachine = CallRecordingMachine(app: app)
            callTracker.restore(app.call)
        }
        if let data = d.data(forKey: "call.meta"),
           var store = try? JSONDecoder().decode(CallMetaStore.self, from: data) {
            store.prune(now: Date())
            callMeta = store
        }
    }

    func setCallEnabled(_ value: Bool) {
        callSettings.enabled = value
        defaults.set(value, forKey: "call.enabled")
        // Off stops the automatic/background capability together and removes any pending closure reminder.
        if !value { clearAppClosedWarning() }
        // The app-closed warning needs the permission as much as the start/end notices do.
        if value { Notifier.requestPermission() }
        refreshFeatures()
        pushHeartbeat()
    }

    func setCallHours(_ value: Int) {
        callSettings.hours = RecordingLimit.clampHours(value)
        defaults.set(callSettings.hours, forKey: "call.hours")
    }

    // MARK: call detection method

    func setCallMethod(_ method: CallDetectionMethod) {
        guard method.isSelectable else { return }
        if method == .deviceHeartbeat, !heartbeatOffered { return }
        callSettings.method = method
        defaults.set(method.rawValue, forKey: "call.method")
        refreshFeatures()
        pushHeartbeat()
    }

    func setHeartbeatSeconds(_ value: Int) {
        callSettings.heartbeatSeconds = HeartbeatInterval.clamp(value)
        defaults.set(callSettings.heartbeatSeconds, forKey: "call.heartbeatSeconds")
        scheduleHeartbeatPush()
    }

    /// The Stepper changes the shown and stored value at once; the device gets the latest value one second after the last
    /// tap, once.
    private func scheduleHeartbeatPush() {
        heartbeatDebounce.change(heartbeatWanted, at: Date())
        guard heartbeatDebounceTask == nil else { return }
        heartbeatDebounceTask = Task { [weak self] in
            while let me = self, let wait = me.heartbeatDebounce.remaining(at: Date()) {
                if let v = me.heartbeatDebounce.takeIfDue(at: Date()) {
                    _ = v
                    me.heartbeatDebounceTask = nil
                    me.pushHeartbeat()
                    return
                }
                try? await Task.sleep(nanoseconds: UInt64(max(0.05, wait) * 1_000_000_000))
            }
            self?.heartbeatDebounceTask = nil
        }
    }

    /// "Device heartbeat" is offered only when the connected device reported the capability.
    var heartbeatOffered: Bool {
        guard let serial = selectedSerial else { return false }
        return HeartbeatPolicy.isOffered(knowledge: lockKnowledge(serial), capabilityBits: cardMeta[serial]?.capabilities,
                                         version: cardMeta[serial]?.firmware.flatMap { FirmwareVersion($0) })
    }

    var heartbeatWanted: UInt8 {
        return HeartbeatPolicy.wantedSeconds(enabled: callSettings.enabled, method: callSettings.method,
                                             interval: callSettings.heartbeatSeconds)
    }

    /// Hands the session what it needs to configure the device after every unlock.
    func configureDeviceFeatures(_ s: CardSession, serial: String) {
        s.liveWanted = liveAudioEnabled && LiveAudio.available
        s.appStateName = { WakeDiagnostics.currentStateName }
        s.appIsActive = { UIApplication.shared.applicationState == .active }
        s.onColorSeen = { [weak self] serial, color in self?.cardColorSeen(serial: serial, color: color) }
        s.backgroundConnect = { [weak self] in self?.appPhase == .background }
        s.heartbeatSeconds = heartbeatWanted
        s.knownFirmware = cardMeta[serial]?.firmware
        heartbeatTracker.reset()
        if let m = cardMeta[serial], let bits = m.capabilities, let f = m.capabilitiesFirmware {
            s.cachedCaps = (f, bits)
        } else {
            s.cachedCaps = nil
        }
    }

    func rememberCapabilities(_ serial: String?, firmware: String, bits: UInt8) {
        guard let serial = serial, pairedCards.contains(where: { $0.serial == serial }) else { return }
        var m = cardMeta[serial] ?? CardMeta()
        guard m.capabilities != bits || m.capabilitiesFirmware != firmware else { return }
        m.capabilities = bits
        m.capabilitiesFirmware = firmware
        cardMeta[serial] = m
        saveMeta()
    }

    /// The setting changed while connected: give the device its new interval now if the link is idle, otherwise at the
    /// next unlock (every connection sends it).
    func pushHeartbeat(attempt: Int = 0) {
        let s = cachedSession
        s?.heartbeatSeconds = heartbeatWanted
        heartbeatTracker.reset()
        guard let s = s, s.isOpen, !accessLimited else { return }
        guard let token = deviceLease.tryAcquire(.diagnostics) else {
            // The link is busy: the latest value is tried again shortly (and every connection sends it anyway).
            guard PushRetry.shouldRetry(attempt: attempt) else { return }
            heartbeatRetryTask?.cancel()
            heartbeatRetryTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(PushRetry.spacing * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.pushHeartbeat(attempt: attempt + 1)
            }
            return
        }
        heartbeatRetryTask?.cancel()
        let firmware = selectedSerial.flatMap { cardMeta[$0]?.firmware }
        Task { [weak self] in
            await s.applyHeartbeat(firmware: firmware)
            self?.deviceLease.release(token)
        }
    }

    /// Logs the card's B7 diagnostics when the link is open and idle (never more than once per 10 s).
    func readCardDiagnostics(reason: String) {
        guard let s = cachedSession, s.isOpen, !accessLimited, diagReadThrottle.allow(at: Date()),
              let token = deviceLease.tryAcquire(.diagnostics) else { return }
        let firmware = selectedSerial.flatMap { cardMeta[$0]?.firmware }
        Task { [weak self] in
            await s.readHeartbeatDiagnostics(reason: reason)
            if reason == "foreground" {
                // The same rate limit covers these: a heartbeat the card stopped (or refused for a pending update) is armed
                // again once, and B8's three pages are logged unless the fault check already read them.
                let faulted = await s.checkHeartbeatFault(firmware: firmware)
                await s.rearmHeartbeatIfNeeded(firmware: firmware)
                if !faulted { await s.readHeartbeatPages(reason: reason) }
            }
            self?.deviceLease.release(token)
        }
    }

    func setShareLogs(_ value: Bool) {
        shareLogs = value
        defaults.set(value, forKey: LogShipping.settingKey)
        logShipper.setEnabled(value)
        log(value ? "Log sharing on" : "Log sharing off")
    }

    func sendLogsNow() {
        Task { [weak self] in _ = await self?.logShipper.sendNow() }
    }

    func setExtendWake(_ value: Bool) {
        extendWake = value
        wakeDiagnostics.extendWake = value
        defaults.set(value, forKey: "diag.extendWake")
    }

    // MARK: restart a stuck device

    /// The selected card can be restarted from the app (firmware 99.29.24 or newer, lock-capable).
    /// Not offered for a minute after the app sent E6 (the card is applying an update).
    func restartBlockedByInstall(_ serial: String, now: Date = Date()) -> Bool {
        return RestartGuard.blocked(lastE6: lastE6Sent[serial], now: now)
    }

    func noteE6Sent(_ serial: String) {
        lastE6Sent[serial] = Date()
        defaults.set(RestartGuard.encode(lastE6Sent), forKey: "firmware.e6At")
    }

    var restartSupported: Bool {
        guard let serial = selectedSerial, !restartBlockedByInstall(serial) else { return false }
        return DeviceRestart.supported(knowledge: lockKnowledge(serial), version: cardMeta[serial]?.firmware.flatMap { FirmwareVersion($0) })
    }

    var stuckAdvice: StuckAdvice {
        guard let serial = selectedSerial else { return .holdTheButton }
        return StuckAdvice.advice(knowledge: lockKnowledge(serial), version: cardMeta[serial]?.firmware.flatMap { FirmwareVersion($0) })
    }

    var restartAllowedNow: Bool {
        return restartSupported && restartTask == nil && !firmwareBusy && !pairBusy && !cardLock.isLocked && addTask == nil
            && !selectedReleased && selectedCard != nil
    }

    /// Only ever started by the user's tap on the confirmation. Restarts, then reconnects, unlocks and reads 24 again.
    func confirmRestart() {
        guard restartAllowedNow, let card = selectedCard else { return }
        restartPhase = .restarting
        restartTask = Task { [weak self] in
            guard let self = self else { return }
            await self.runRestart(card)
            self.restartTask = nil
        }
    }

    private func runRestart(_ card: PairedCard) async {
        log("Restart requested for \(card.name)")
        guard let lease = await deviceLease.acquire(.firmware) else {
            restartPhase = .failed(Copy.Link.unreachable)
            return
        }
        defer { deviceLease.release(lease) }
        await pausePersistentLoop()
        let s = session
        var sent = false
        do {
            s.tolerateStuck = true
            defer { s.tolerateStuck = false }
            if !(s.isOpen && s.openPeripheralID == card.peripheralUUID) {
                try await openLink(card, connectTimeout: 20, scan: false)
            }
            s.resetForNewOperation(keepLink: true)
            // Checked again here: nothing is sent within a minute of an install, whatever the UI showed.
            guard !restartBlockedByInstall(card.serial) else {
                log("Restart: an update was installed less than a minute ago; not sending AF")
                restartPhase = .failed(Copy.Restart.failed)
                await s.disconnect()
                startPersistentLoop()
                return
            }
            let result = await s.restartDevice()
            if result == .updateOpen {
                // The card refused: no retry loop, the user is told what to do.
                await s.disconnect()
                restartPhase = .failed(Copy.Restart.updateOpen)
                startPersistentLoop()
                return
            }
            sent = result == .restarted
        } catch {
            if !isCancellationError(error) { log("Restart: \(error.localizedDescription)") }
        }
        await s.disconnect()
        guard sent else {
            restartPhase = .failed(Copy.Restart.failed)
            startPersistentLoop()
            return
        }
        // The card is rebooting: reconnect, unlock (the key normally survives) and read 24 again.
        let deadline = Date().addingTimeInterval(DeviceRestart.reconnectBudget)
        var attempt = 0
        while !Task.isCancelled {
            attempt += 1
            do {
                try await openLink(card, connectTimeout: 10, scan: true)
                let info = try await s.deviceInfo()
                recordMeta(serial: card.serial, info: info, storage: nil)
                deviceStuck = false
                restartPhase = .idle
                log("Restart finished: the device answers again (attempt \(attempt))")
                startPersistentLoop()
                return
            } catch {
                if error is CardLockFailure {
                    // It came back locked: the pairing prompt takes over.
                    deviceStuck = false
                    restartPhase = .idle
                    return
                }
                if Date() > deadline || Task.isCancelled { break }
                await s.disconnect()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        restartPhase = .failed(Copy.Restart.failed)
        startPersistentLoop()
    }

    func dismissRestartFailure() { if case .failed = restartPhase { restartPhase = .idle } }

    // MARK: live audio

    func setLiveAudioEnabled(_ requested: Bool) {
        let value = requested && LiveAudio.available
        liveAudioEnabled = value
        defaults.set(value, forKey: "live.enabled")
        cachedSession?.liveWanted = value
        if value { startPersistentLoop() }
        refreshFeatures()
        applyLiveMode()
    }

    private var recordingNow: Bool {
        return liveStreamer.isActive || callMachine.app != nil || (cachedSession?.lastRecordState.map { !$0.state.isIdle } ?? false)
    }

    /// Puts the card into the mode the setting asks for, only while idle; a change during a recording waits for its end.
    func applyLiveMode() {
        guard let s = cachedSession, s.isOpen, !accessLimited, let token = deviceLease.tryAcquire(.diagnostics) else {
            liveModeDeferred = true
            return
        }
        Task { [weak self] in
            guard let self = self else { return }
            let action = await s.applyRecordMode(recording: self.recordingNow)
            self.liveModeDeferred = (action == .deferred)
            self.deviceLease.release(token)
        }
    }

    func applyDeferredLiveMode() {
        guard liveModeDeferred, !recordingNow else { return }
        applyLiveMode()
    }

    // MARK: low battery alerts

    func setLowBatteryAlerts(_ value: Bool) {
        lowBatteryAlerts = value
        defaults.set(value, forKey: "battery.alerts")
        // Asks only while the permission is undetermined; the same flow as the call-recording notices.
        if value { Notifier.requestPermission() }
        updateBatteryPolling()
    }

    /// Every battery reading the app gets (the 24 read on connect/sync/poll, the heartbeat byte) ends here.
    func feedBattery(serial: String?, level: Int, charging: Bool, usb: Bool) {
        guard lowBatteryAlerts, let serial = serial else { return }
        let old = batteryAlertStore.state(serial)
        let (new, alert) = LowBatteryPolicy.evaluate(old, level: level, charging: charging, usb: usb)
        if new != old {
            batteryAlertStore.states[serial] = new
            if let data = try? JSONEncoder().encode(batteryAlertStore) { defaults.set(data, forKey: "battery.alertState") }
        }
        guard let alert = alert else { return }
        log("Low battery alert: \(level)%")
        Notifier.post(title: LowBatteryPolicy.title(alert), body: LowBatteryPolicy.body(alert))
    }

    var batteryPollWanted: Bool {
        return callSettings.enabled && callSettings.method == .backgroundAudio && lowBatteryAlerts
    }

    /// Starts or stops the 5-minute battery poll (background-audio mode only).
    func updateBatteryPolling() {
        guard batteryPollWanted else {
            batteryPollTask?.cancel()
            batteryPollTask = nil
            return
        }
        guard batteryPollTask == nil else { return }
        batteryPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(BatteryPollPolicy.interval * 1_000_000_000))
                guard let self = self, !Task.isCancelled else { return }
                await self.pollBatteryOnce()
            }
        }
    }

    private func pollBatteryOnce() async {
        let s = cachedSession
        guard BatteryPollPolicy.shouldPoll(callRecording: callSettings.enabled, method: callSettings.method,
                                           alertsOn: lowBatteryAlerts, linkOpen: s?.isOpen == true,
                                           leaseFree: deviceLease.isFree, firmwareBusy: firmwareBusy,
                                           limited: accessLimited, callActive: callMonitor.activeCallCount > 0),
              let session = s, let token = deviceLease.tryAcquire(.diagnostics) else { return }
        defer { deviceLease.release(token) }
        // The 24 read reports battery, charging and USB; it lands in recordMeta, which feeds the alert logic.
        _ = try? await session.deviceInfo()
    }

    // MARK: wakes and telemetry

    /// Any characteristic update wakes a suspended app. With the heartbeat method every wake reconciles the calls
    /// CXCallObserver reports right now (one long-lived observer) and lets the call-recording logic start or stop.
    /// One line per heartbeat: every beat while the app is not active, once a minute while it is.
    func logBeat(_ frame: HeartbeatFrame) {
        let now = Date()
        let active = UIApplication.shared.applicationState == .active
        let elapsed = backgroundBeats.beat(seq: frame.seq, at: now)
        if !active {
            log(WakeLines.heartbeatWake(elapsed: elapsed, seq: frame.seq))
        }
        guard BeatLogPolicy.shouldLog(active: active, last: lastBeatLine, now: now) else { return }
        lastBeatLine = now
        log(WakeLines.beat(seq: frame.seq, state: WakeDiagnostics.currentStateName,
                           remaining: WakeDiagnostics.remaining, calls: callMonitor.activeCallCount))
    }

    func deviceWoke(heartbeat: Bool) {
        let active = UIApplication.shared.applicationState == .active
        if !active { backgroundBeats.notification() }
        // The observer's calls: for a heartbeat wake or while a call exists, at most once per 10 s (a file download wakes
        // the app on every notification).
        // The throttle and the cheap "is a call counted at all" check come first; the CallKit snapshot is only built when
        // a line may actually be written.
        let nowForSnapshot = Date()
        if (heartbeat || callMonitor.activeCallCount > 0), SnapshotLogPolicy.due(last: lastSnapshotLine, now: nowForSnapshot) {
            let snapshot = callMonitor.snapshotLines
            if SnapshotLogPolicy.shouldLog(heartbeat: heartbeat, callsEmpty: snapshot.isEmpty, last: lastSnapshotLine, now: nowForSnapshot) {
                lastSnapshotLine = nowForSnapshot
                log(WakeLines.callSnapshot(snapshot, state: WakeDiagnostics.currentStateName))
            }
        }
        wakeDiagnostics.wake(source: heartbeat ? "B5" : "ble")
        guard callSettings.enabled else { return }
        let now = Date()
        telemetry.woke(at: now)
        sampleBatteryIfDue(foreground: false)
        guard callSettings.method == .deviceHeartbeat,
              WakePolicy.shouldReconcile(isHeartbeat: heartbeat, last: lastWakeHandled, now: now) else { return }
        lastWakeHandled = now
        trackCalls()
        evaluateCallSoon()
    }

    func sampleBatteryIfDue(foreground: Bool) {
        let now = Date()
        guard callSettings.enabled,
              BatterySamplePolicy.shouldSample(last: lastBatterySample, now: now, foreground: foreground) else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        lastBatterySample = now
        log(BatterySamplePolicy.line(method: callSettings.method, level: UIDevice.current.batteryLevel,
                                     charging: UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full))
    }

    /// "Vibrate on record start and stop": stored here, pushed to the device after every unlock and, when the link is
    /// idle and open, at once. When the link is busy it applies at the next connection.
    func setHapticsEnabled(_ value: Bool) {
        hapticsEnabled = value
        defaults.set(value, forKey: "haptics.record")
        let s = cachedSession
        s?.hapticsMask = Haptics.mask(enabled: value)
        guard let s = s, s.isOpen, !accessLimited, let token = deviceLease.tryAcquire(.diagnostics) else { return }
        let version = selectedSerial.flatMap { cardMeta[$0]?.firmware }.flatMap { FirmwareVersion($0) }
        Task { [weak self] in
            await s.applyHaptics(version: version)
            self?.deviceLease.release(token)
        }
    }

    /// The row is shown for devices that could have it: not for a device known to be plain.
    var hapticsRowVisible: Bool {
        guard let serial = selectedSerial else { return false }
        return lockKnowledge(serial) != .stock
    }

    func setCallNotify(_ value: Bool) {
        callSettings.notify = value
        defaults.set(value, forKey: "call.notify")
        if value { Notifier.requestPermission() }
    }

    func setCleanupEnabled(_ value: Bool) {
        cleanup.enabled = value
        defaults.set(value, forKey: "cleanup.enabled")
    }

    private func saveCallApp() {
        if let app = callMachine.app, let data = try? JSONEncoder().encode(app) {
            defaults.set(data, forKey: "call.app")
        } else {
            defaults.removeObject(forKey: "call.app")
        }
    }

    func saveCallMeta() {
        if let data = try? JSONEncoder().encode(callMeta) { defaults.set(data, forKey: "call.meta") }
    }

    /// Feeds the counted calls to the tracker and keeps the app-started recording's call info current.
    func trackCalls() {
        let counted = callMonitor.countedCalls
        if counted.isEmpty {
            telemetry.callEnded()
        } else {
            telemetry.callStarted(method: callSettings.method, at: Date())
        }
        let ended = callTracker.observe(counted, connectedSignal: callMonitor.connectedSeen, now: Date())
        if counted.isEmpty { callMonitor.clearConnectedSeen() }
        let before = callMachine.app?.call
        callMachine.attachCall(ended ?? callTracker.current)
        if callMachine.app?.call != before { saveCallApp() }
    }

    /// Moves the finished call info to the pending map, keyed like the uploaded file, before the recording is forgotten.
    private func archiveCall(_ app: AppRecording?, now: Date = Date()) {
        guard let app = app, let raw = app.filename, var info = app.call else { return }
        let name = (raw as NSString).lastPathComponent
        if info.callEndedAt == nil { info.callEndedAt = max(now, info.callStartedAt) }
        callMeta.add(key: RecordingID(cardSerial: app.serial, name: name).key, info: info, now: now)
        saveCallMeta()
    }

    // MARK: persistent connection

    var persistentWanted: Bool {
        return (callSettings.enabled || liveAudioEnabled) && selectedCard != nil && !selectedReleased && !pairedCards.isEmpty
    }

    /// Re-applies everything that depends on settings, selection, release and Bluetooth state.
    func refreshFeatures() {
        if UIFixture.active { return }
        updateBatteryPolling()
        if callSettings.keepAlive {
            silentAudio.start()
        } else {
            silentAudio.stop()
        }
        if persistentWanted {
            startPersistentLoop()
        } else {
            dropLinkSoon()
        }
        updateLimitWatchdog()
        evaluateCallSoon()
    }

    func updateLimitWatchdog() {
        if callMachine.app == nil {
            limitTask?.cancel()
            limitTask = nil
            return
        }
        if limitTask != nil { return }
        limitTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let me = self, let app = me.callMachine.app else { break }
                let secs = LimitClock.secondsUntilNextCheck(app, now: Date(), fallbackLimitSec: me.callSettings.limitSec)
                try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
                if Task.isCancelled { break }
                self?.evaluateCallSoon()
            }
            self?.limitTask = nil
        }
    }

    /// The device pushed `01 01 <state> <filename>` (its own 5 h cap, or any stop it announces on its own).
    func deviceStoppedRecording(_ reply: StartRecordReply) {
        liveStreamer.noteCardFilename(reply.filename)
        let snapshot = callMachine.app
        guard callMachine.deviceStopped(filename: reply.filename) else {
            log("Device stopped a recording that this app didn't start")
            noteRecordingStopped(StoppedRecording(filename: reply.filename, durationS: nil))
            return
        }
        archiveCall(snapshot)
        saveCallApp()
        updateLimitWatchdog()
        log("The device stopped the call recording on its own")
        if callSettings.notify { Notifier.post(title: CallNotice.savedTitle, body: CallNotice.savedBody) }
        if control.canStart && addTask == nil && addPhase == nil, !accessLimited, let card = selectedCard, !releasedSerials.contains(card.serial) {
            startRun(.sync)
        }
    }

    /// A recording ended that this app did not stop through its own transaction (button, 5 h cap): sync it after a short
    /// debounce, held back while a call, a run, an update, a lock or pairing is active.
    func noteRecordingStopped(_ stopped: StoppedRecording) {
        if UIFixture.active { return }
        log("Recording stopped on the device\(stopped.filename.map { ": \($0)" } ?? "")")
        guard autoSync else { return }
        stopPlan.noteStop(at: Date())
        scheduleStopSync()
    }

    private func scheduleStopSync() {
        guard stopSyncTask == nil else { return }
        stopSyncTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let me = self, let wait = me.stopPlan.nextLook(at: Date()) else { break }
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                if Task.isCancelled { break }
                self?.stopSyncTick()
            }
            self?.stopSyncTask = nil
        }
    }

    private func stopSyncTick() {
        let blockers = StopSyncBlockers(autoSyncOn: autoSync,
                                        callActive: callMachine.app != nil || callMonitor.activeCallCount > 0,
                                        runActive: control.running || addTask != nil || addPhase != nil,
                                        firmwareBusy: firmwareBusy || FirmwarePolicy.syncPaused(firmwareStatus),
                                        lockedOrPairing: cardLock.isLocked || pairBusy || accessLimited,
                                        background: appPhase == .background)
        guard stopPlan.evaluate(at: Date(), blockers: blockers) == .fire else { return }
        log("Syncing after the recording stopped")
        autoSyncNow()
        if !control.running { stopPlan.retry(at: Date()) }
    }

    /// Pull-to-refresh on Home: also reads the card's status when the link is open and idle.
    func refreshCardOnPull() {
        guard let session = cachedSession, session.isOpen, !accessLimited, !firmwareBusy,
              let token = deviceLease.tryAcquire(.diagnostics) else { return }
        Task { [weak self] in
            _ = try? await session.deviceInfo()
            self?.deviceLease.release(token)
        }
    }

    func startListPoll() {
        if UIFixture.active || listPollTask != nil || appPhase != .active { return }
        listPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let me = self else { return }
                let delay = me.listPoll.nextDelay(at: Date(), foreground: me.appPhase == .active,
                                                  hasServer: me.serverConfig != nil && !me.accessLimited)
                if let d = delay, d <= 0, me.serverListLoad == nil {
                    me.refreshServerList()
                    continue
                }
                let wait = delay.map { $0 > 0 ? $0 : 5 } ?? 5
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
    }

    func stopListPoll() {
        listPollTask?.cancel()
        listPollTask = nil
    }

    func linkLost() {
        log("Device link lost")
        liveStreamer.finish(reason: LiveEndReason.linkLost)
        if persistentWanted { startPersistentLoop() }
    }

    func startPersistentLoop() {
        guard persistentTask == nil, persistentWanted, !control.running, addTask == nil, !firmwareBusy,
              bluetooth == .ready, !cardLock.isLocked, !pairBusy, deviceLease.isFree else { return }
        persistentSeq += 1
        let seq = persistentSeq
        persistentTask = Task { [weak self] in
            await self?.persistentLoop()
            if self?.persistentSeq == seq { self?.persistentTask = nil }
        }
    }

    func pausePersistentLoop() async {
        guard let t = persistentTask else { return }
        persistentSeq += 1
        t.cancel()
        await t.value
        persistentTask = nil
    }

    func dropLinkSoon() {
        Task { [weak self] in
            guard let self = self else { return }
            await self.pausePersistentLoop()
            // The wait above can span a reconnect, a new sync or a pairing: the decision is made again afterwards, and the
            // link is cut while holding the lease so nothing starts on it in between.
            guard !self.persistentWanted, !self.control.running, self.addTask == nil, !self.pairBusy,
                  let s = self.cachedSession, s.isOpen,
                  let token = self.deviceLease.tryAcquire(.snapshot) else { return }
            await s.disconnect(reason: "the persistent link is no longer wanted")
            self.deviceLease.release(token)
            if self.persistentWanted { self.startPersistentLoop() }
        }
    }

    private func persistentLoop() async {
        var failures = 0
        while !Task.isCancelled && persistentWanted && !control.running && addTask == nil {
            guard let card = selectedCard else { break }
            let s = session
            if s.isOpen && s.openPeripheralID == card.peripheralUUID {
                failures = 0
                await s.waitForLinkDrop()
                if s.isOpen { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                continue
            }
            do {
                let background = appPhase == .background
                try await openLink(card, connectTimeout: BackgroundLinkPolicy.connectTimeout(background: background),
                                   scan: BackgroundLinkPolicy.allowScan(wanted: failures > 0 && failures % 3 == 0, background: background))
                failures = 0
                log("Device connected and kept open")
                evaluateCallSoon()
            } catch {
                if Task.isCancelled || isCancellationError(error) { break }
                if error is CardLockFailure {
                    log("Device is locked; not retrying until the device is paired")
                    await s.disconnect()
                    break
                }
                if error is DeviceStuck {
                    log("Device isn't responding; waiting for the user to restart it")
                    await s.disconnect()
                    break
                }
                failures += 1
                log("Keeping the device connected failed: \(error.localizedDescription)")
                await s.disconnect()
                let wait = UInt64(min(60, 5 * failures))
                try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
            }
        }
        if let s = cachedSession, !s.isOpen { await s.disconnect() }
    }

    /// Connects and opens the paired device: by its saved identifier first, by scanning for its serial otherwise.
    func openLink(_ card: PairedCard, connectTimeout: Double, scan: Bool,
                  allowPairing: Bool = false, onPairProgress: (@MainActor (CardPairingState) -> Void)? = nil) async throws {
        // A device that answers the link but not its commands is reconnected and asked again for up to 30 s before the
        // user is told "Can't reach the device"; a slow radio is not an error. Cancel and Release end the wait at once.
        let started = Date()
        var pairing = allowPairing
        while true {
            do {
                try await openLinkOnce(card, connectTimeout: max(connectTimeout, LinkTimeouts.connect), scan: scan,
                                       allowPairing: pairing, onPairProgress: onPairProgress)
                linkProblem = nil
                deviceStuck = false
                return
            } catch {
                if error is DeviceStuck, !LinkRetry.shouldRetry(error: error, elapsed: Date().timeIntervalSince(started)) {
                    deviceStuck = true
                    linkProblem = nil
                }
                guard LinkRetry.shouldRetry(error: error, elapsed: Date().timeIntervalSince(started)) else {
                    if error is DeviceUnreachable { linkProblem = DeviceUnreachable.message }
                    throw error
                }
                log("Device didn't answer; reconnecting (\(Int(Date().timeIntervalSince(started))) s of \(Int(LinkTimeouts.silentRetryBudget)) s)")
                await cachedSession?.disconnect()
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 1_000_000_000)
                pairing = allowPairing
            }
        }
    }

    private func openLinkOnce(_ card: PairedCard, connectTimeout: Double, scan: Bool,
                              allowPairing: Bool, onPairProgress: (@MainActor (CardPairingState) -> Void)?) async throws {
        startBluetooth()
        let s = session
        s.targetSerial = card.serial
        s.lockKnowledge = lockKnowledge(card.serial)
        s.hapticsMask = Haptics.mask(enabled: hapticsEnabled)
        configureDeviceFeatures(s, serial: card.serial)
        s.allowPairing = allowPairing
        s.onPairProgress = onPairProgress
        defer {
            s.allowPairing = false
            s.onPairProgress = nil
        }
        if s.isOpen && s.openPeripheralID != card.peripheralUUID {
            await s.disconnect()
        }
        s.resetForNewOperation()
        try await s.ensurePoweredOn()
        var selected = false
        if !scan {
            do {
                try s.selectKnown(card.peripheralUUID)
                selected = true
            } catch {
                log("Saved device identifier not usable; searching: \(error.localizedDescription)")
            }
        }
        if !selected && appPhase == .background {
            log("Device not known to Bluetooth yet; not scanning in the background (state=\(WakeDiagnostics.currentStateName))")
            throw SyncFailure("The device isn't known to Bluetooth yet")
        }
        if !selected {
            var kind = CardMatch.noMatch
            let found = try await s.scan(timeout: 12) { hit in
                let m = CardMatcher.decide(advertSerial: hit.serial, advertID: hit.id, paired: card)
                if m.isMatch {
                    kind = m
                    return true
                }
                return false
            }
            guard let id = found else { throw SyncFailure("The device isn't nearby") }
            if kind == .exactNewUUID { updatePeripheralUUID(serial: card.serial, uuid: id) }
            try s.select(id)
        }
        try await s.connectAndOpen(attempts: 1, connectTimeout: connectTimeout)
    }

    // MARK: call recording

    /// Keeps the app running long enough for the BLE start/stop command when a call interrupts the app.
    @MainActor
    final class CallBackgroundTask {
        private var id = UIBackgroundTaskIdentifier.invalid

        func begin() {
            guard id == .invalid else { return }
            id = UIApplication.shared.beginBackgroundTask(withName: "opencardmic.call") { [weak self] in
                Task { @MainActor in self?.end() }
            }
        }

        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }

    func evaluateCallSoon() {
        callDirty = true
        guard callTask == nil else { return }
        callTask = Task { [weak self] in
            while let me = self, me.callDirty {
                me.callDirty = false
                await me.evaluateCallOnce()
            }
            self?.callTask = nil
        }
    }

    private func evaluateCallOnce() async {
        callEvaluating = true
        defer { callEvaluating = false }
        if firmwareBusy || accessLimited || pairBusy { return }
        let settings = callSettings
        let serial = callMachine.app?.serial ?? selectedSerial
        guard let card = pairedCards.first(where: { $0.serial == serial }) else {
            if callMachine.app != nil { archiveCall(callMachine.app); callMachine.finished(); saveCallApp() }
            return
        }
        let released = releasedSerials.contains(card.serial)
        let calls = callMonitor.activeCallCount
        let expired = callMachine.app.map { LimitClock.isExpired($0, now: Date(), fallbackLimitSec: settings.limitSec) } ?? false
        if expired { log("Call recording: the safety limit has passed") }
        if !callMachine.needsDeviceState(enabled: settings.enabled, released: released, activeCalls: calls, limitExpired: expired) {
            let a = callMachine.decide(enabled: settings.enabled, released: released, activeCalls: calls, device: nil,
                                       limitExpired: expired)
            if a == .forget {
                log("Call recording: released device left alone; it stops at its safety limit")
                archiveCall(callMachine.app)
                callMachine.finished()
                saveCallApp()
            }
            return
        }
        if diagnosticBusy || addTask != nil { return }
        let bgTask = CallBackgroundTask()
        bgTask.begin()
        defer { bgTask.end() }
        let plan = CallPreemptionPolicy.plan(enabled: settings.enabled, released: released, activeCalls: calls,
                                             appRecording: callMachine.app != nil, runActive: control.running,
                                             stopping: control.stopState == .stopping)
        if plan == .stopRunThenStart {
            log("A call connected during a sync: stopping the sync to start recording")
            requestStop(.preemptedByCall)
        }
        if control.running {
            var waited = 0
            while control.running && waited < 150 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                waited += 1
            }
            if control.running {
                log("The sync didn't finish stopping in time; the recording will start on the next wake")
                return
            }
        }

        guard let leaseToken = await deviceLease.acquire(.call) else {
            log("Call recording: the device link is busy; trying again on the next wake")
            return
        }
        defer { deviceLease.release(leaseToken) }
        await pausePersistentLoop()
        var syncAfter = false
        do {
            let s = session
            if !(s.isOpen && s.openPeripheralID == card.peripheralUUID) {
                try await openLink(card, connectTimeout: 20, scan: false)
            }
            s.resetForNewOperation(keepLink: true)
            let info = try await s.deviceInfo()
            let state = RecordState(code: info.recState)
            if let uncertain = callMachine.uncertainStart {
                let name = s.recordFilename(since: uncertain.startedAt)
                let verdict = callMachine.resolveUncertain(device: state, filename: name, serial: card.serial, limitSec: settings.limitSec)
                switch verdict {
                case .adopted:
                    log("Call recording: the card is recording from our uncertain start (\(name ?? "name unknown")); treating it as ours")
                    callMachine.attachCall(callTracker.current)
                    saveCallApp()
                    updateLimitWatchdog()
                case .cleared:
                    log("Call recording: the uncertain start left nothing to stop")
                case .none:
                    break
                }
            }
            let action = callMachine.decide(enabled: settings.enabled, released: released,
                                            activeCalls: callMonitor.activeCallCount, device: state,
                                            limitExpired: expired)
            switch action {
            case .start:
                let reply = try await s.startRecording()
                if let r = reply, r.ok {
                    callMachine.started(serial: card.serial, filename: r.filename, at: Date(), limitSec: settings.limitSec)
                    callMachine.attachCall(callTracker.current)
                    saveCallApp()
                    updateLimitWatchdog()
                    log("Call recording started (limit \(settings.hours) h)")
                    liveStreamer.noteCardFilename(r.filename)
                    if let line = telemetry.recordingStarted(at: Date()) { log(line) }
                    if settings.notify { Notifier.post(title: CallNotice.startedTitle, body: CallNotice.startedBody) }
                } else {
                    // An explicit refusal is clean; no reply at all may still have started the card.
                    callMachine.startFailed(ambiguous: reply == nil)
                    log(reply == nil ? "Call recording: no reply to the start command; checking the card at the next read"
                                     : "Call recording: the device did not accept the start command")
                }
                callDirty = true
            case .stop:
                let verdict = try await s.stopRecording()
                if verdict == .stopped {
                    trackCalls()
                    let finished = callMachine.app
                    var deleted = false
                    // The live stream (if any) ends with the call info; the card recording is handled as always.
                    liveStreamer.noteCardFilename(finished?.filename)
                    liveStreamer.finish(reason: LiveEndReason.stopped)
                    if MissedCallPolicy.shouldDelete(finished?.call, filename: finished?.filename),
                       let raw = finished?.filename {
                        let name = (raw as NSString).lastPathComponent
                        deleted = (try? await s.deleteFile(name: name)) ?? false
                        log(deleted ? "Missed call: deleted the ringing recording \(name)"
                                    : "Missed call: could not delete the ringing recording \(name); it will sync normally")
                    }
                    if !deleted { archiveCall(finished) }
                    callMachine.finished()
                    saveCallApp()
                    updateLimitWatchdog()
                    log("Call recording stopped")
                    await s.playCue(.recordingStopped, recording: false)
                    logShipper.requestShip()
                    if !deleted {
                        if settings.notify { Notifier.post(title: CallNotice.savedTitle, body: CallNotice.savedBody) }
                        syncAfter = true
                    }
                    callDirty = true
                    applyDeferredLiveMode()
                } else {
                    log("Call recording: the stop was not confirmed (\(verdict)); will retry on the next wake")
                }
            case .forget:
                log("Call recording: the device is already idle")
                liveStreamer.finishSoon(reason: LiveEndReason.stopped)
                archiveCall(callMachine.app)
                callMachine.finished()
                saveCallApp()
                updateLimitWatchdog()
            case .none:
                break
            }
            if !persistentWanted { await s.disconnect() }
        } catch {
            callMachine.startFailed(ambiguous: true)
            if !isCancellationError(error) { log("Call recording: \(error.localizedDescription)") }
            await session.disconnect()
        }
        startPersistentLoop()
        if syncAfter && control.canStart && addTask == nil && addPhase == nil && !releasedSerials.contains(card.serial) {
            startRun(.sync)
        }
    }

    // MARK: diagnostics

    func runDiagnostic(_ action: DiagnosticAction) {
        guard !diagnosticBusy, !control.running, !firmwareBusy, !accessLimited, !pairBusy, addTask == nil, let card = selectedCard, !selectedReleased else {
            log("Diagnostics unavailable: needs an idle app and a device that isn't released")
            return
        }
        guard let token = deviceLease.tryAcquire(.diagnostics) else {
            log("Diagnostics unavailable: the device link is in use")
            return
        }
        diagnosticBusy = true
        Task { [weak self] in
            guard let self = self else { return }
            await self.diagnosticOnce(action, card: card)
            self.diagnosticBusy = false
            self.deviceLease.release(token)
        }
    }

    private func diagnosticOnce(_ action: DiagnosticAction, card: PairedCard) async {
        await pausePersistentLoop()
        do {
            let s = session
            if !(s.isOpen && s.openPeripheralID == card.peripheralUUID) {
                try await openLink(card, connectTimeout: 20, scan: true)
            }
            s.resetForNewOperation(keepLink: true)
            switch action {
            case .startTest:
                let r = try await s.startRecording()
                log("Diagnostics: start test recording → \(String(describing: r)); the app stops it after 10 s")
                if r?.ok == true {
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 10_000_000_000)
                        self?.runDiagnostic(.stop)
                    }
                }
            case .stop:
                let v = try await s.stopRecording()
                log("Diagnostics: stop recording → \(v)")
            case .readState:
                let info = try await s.deviceInfo()
                log("Diagnostics: record state \(RecordState(code: info.recState)), last update \(String(describing: s.lastRecordState))")
            }
            if !persistentWanted { await s.disconnect() }
        } catch {
            log("Diagnostics failed: \(error.localizedDescription)")
            await session.disconnect()
        }
        startPersistentLoop()
    }

    // MARK: lock probe

    /// Finds out whether the selected device is locked without waiting for a sync: connect, A3, read, disconnect.
    /// Runs when the state is unknown (launch, foreground, a newly selected device) and nothing else uses the link.
    func probeLockIfNeeded() {
        if UIFixture.active { return }
        guard cardLock == .unknown, !probing, linkProblem == nil, bluetooth == .ready, appPhase != .background,
              let card = selectedCard, !selectedReleased, !persistentWanted, !control.running, addTask == nil,
              !firmwareBusy, !pairBusy, !diagnosticBusy,
              let token = deviceLease.tryAcquire(.probe, onPreempt: { [weak self] _ in
                  self?.probeTask?.cancel()
                  self?.cachedSession?.cancelPendingWaits()
              }) else { return }
        probing = true
        probeTask = Task { [weak self] in
            guard let self = self else { return }
            await self.pausePersistentLoop()
            do {
                // The unlock result arrives through onLockStatus and the version read through onDeviceInfo.
                try await self.openLink(card, connectTimeout: 15, scan: false)
                if !self.persistentWanted { await self.session.disconnect() }
            } catch {
                if !isCancellationError(error) { self.log("Device check: \(error.localizedDescription)") }
                await self.cachedSession?.disconnect()
            }
            self.probing = false
            self.probeTask = nil
            self.deviceLease.release(token)
            self.startPersistentLoop()
            self.servePairingRequest()
        }
    }

    func lockKnowledge(_ serial: String) -> LockKnowledge {
        switch cardMeta[serial]?.lockCapable {
        case true?: return .lockCapable
        case false?: return .stock
        case nil: return .unknown
        }
    }

    /// Remembered per serial: true answered A3, false answered 24 without A3 (a plain card).
    func rememberLockKnowledge(_ serial: String?, _ k: LockKnowledge) {
        guard let serial = serial, pairedCards.contains(where: { $0.serial == serial }), k != .unknown else { return }
        var m = cardMeta[serial] ?? CardMeta()
        let value = (k == .lockCapable)
        guard m.lockCapable != value else { return }
        m.lockCapable = value
        cardMeta[serial] = m
        saveMeta()
    }

    /// "Retry" on the can't-reach state: probe again.
    func retryDeviceCheck() {
        linkProblem = nil
        if cardLock != .unknown, !cardLock.isLocked { cardLock = .unknown }
        probeLockIfNeeded()
    }

    // MARK: delete from device after backup

    /// Runs at the end of a sync, after uploads, while the device is still connected. Every decision is
    /// logged; the batch stops on the first failure or ambiguity.
    func runCleanup(card: PairedCard, uploader: Uploader, gen: Int) async {
        let settings = cleanup
        guard settings.enabled, !accessLimited else { return }
        let s = session
        let keys = serverKeys()
        var deleted = 0
        status = "Cleaning up device…"
        do {
            try checkRun(gen)
            s.resetForNewOperation(keepLink: true)
            s.clearRecordStateUpdate()
            let info = try await s.deviceInfo()
            let baseState = RecordState(code: info.recState)
            let entries = try await s.listFiles()
            log("Cleanup: \(entries.count) recordings on the device")
            batch: for entry in entries.sorted(by: { $0.name < $1.name }) {
                try checkRun(gen)
                guard RecordingFilename.isValid(entry.name), let size = entry.size else {
                    log("Cleanup: \(entry.name) skipped: invalid name or unknown size")
                    continue
                }
                let sha = receipts.sha256(servers: keys, serial: card.serial, name: entry.name, size: size)
                if sha == nil {
                    log("Cleanup: \(entry.name) skipped: no receipt digest")
                    continue
                }
                let st: StatusResult
                do {
                    st = try await uploader.status(name: entry.name)
                } catch {
                    if isCancellationError(error) { throw CancellationError() }
                    st = .other(0)
                }
                var state = baseState
                var recordingName: String? = nil
                if let u = s.lastRecordState {
                    state = u.state
                    if !u.state.isIdle { recordingName = u.filename }
                }
                let input = CleanupInput(settings: settings,
                                         released: releasedSerials.contains(card.serial),
                                         stopping: !control.isCurrent(gen),
                                         connectedSerial: card.serial,
                                         deviceState: state,
                                         recordingFilename: recordingName,
                                         receipt: CleanupReceipt(serial: card.serial, name: entry.name, size: size, sha256: sha),
                                         listedSize: entry.size,
                                         listed: true,
                                         status: st)
                switch CleanupPolicy.evaluate(name: entry.name, input) {
                case .blocked(let reason):
                    log("Cleanup: \(entry.name) not eligible (\(reason.rawValue))")
                    if reason.abortsBatch {
                        log("Cleanup stopped")
                        break batch
                    }
                case .eligible:
                    log("Cleanup: deleting \(entry.name) (server has the exact copy)")
                    let ok = try await s.deleteFile(name: entry.name)
                    guard ok else {
                        log("Cleanup: the device did not confirm the delete of \(entry.name); stopped")
                        break batch
                    }
                    let fresh = try await s.listFiles()
                    if fresh.contains(where: { $0.name == entry.name }) {
                        log("Cleanup: \(entry.name) is still listed after the delete; stopped")
                        break batch
                    }
                    deleted += 1
                    removeFromDeviceListing(serial: card.serial, name: entry.name)
                    log("Cleanup: deleted \(entry.name)")
                }
            }
        } catch {
            if isCancellationError(error) {
                log("Cleanup interrupted")
            } else {
                log("Cleanup failed: \(error.localizedDescription)")
            }
        }
        if deleted > 0 {
            var meta = cardMeta[card.serial] ?? CardMeta()
            meta.cleanupDeleted = (meta.cleanupDeleted ?? 0) + deleted
            cardMeta[card.serial] = meta
            saveMeta()
            if control.isCurrent(gen), let infoNow = try? await s.deviceInfo() {
                let storage = try? await readStorage(s, fallback: infoNow)
                recordMeta(serial: card.serial, info: infoNow, storage: storage)
            }
            log("Cleanup: \(deleted) recordings deleted from the device")
        }
    }
}

extension SyncController {
    /// The app is being terminated (applicationWillTerminate). Posts the "call recording is off" notice at once when
    /// that is the case; a normal suspension never reaches this.
    func appWillTerminate() {
        logStore.flushSync()
        guard AppClosedWarning.shouldPost(callRecordingEnabled: callSettings.enabled,
                                          keepAliveRunning: silentAudio.isRunning || callSettings.backgroundServiceActive, terminating: true) else { return }
        Notifier.postNow(id: AppClosedWarning.identifier, title: Copy.Calls.closedTitle, body: Copy.Calls.closedBody)
    }

    /// Next launch: the notice has done its job.
    func clearAppClosedWarning() {
        Notifier.remove(id: AppClosedWarning.identifier)
    }
}
