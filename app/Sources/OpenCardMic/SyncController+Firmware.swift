import Foundation
import SwiftUI
import UIKit

// Firmware updates: the server check, the Update screen's device reads, and the install run. Every decision
// lives in Firmware.swift; the BLE work is in FirmwareInstaller and CardSession. While an install runs,
// `firmwareBusy` keeps sync, call recording, cleanup, diagnostics and the persistent link out of the way.

struct FirmwarePhoneState: Equatable {
    var callActive: Bool
    var battery: Int?
    var charging: Bool
}

private struct FirmwareBlockedError: Error {}

@MainActor
extension SyncController {
    // MARK: status

    var firmwareVersion: FirmwareVersion? {
        return selectedMeta?.firmware.flatMap { FirmwareVersion($0) }
    }

    private func releaseKey(_ serial: String) -> String { return "firmware.release.\(serial)" }
    private func checkedKey(_ serial: String) -> String { return "firmware.checked.\(serial)" }
    private func attemptKey(_ serial: String) -> String { return "firmware.attempt.\(serial)" }
    private func releaseServerKey(_ serial: String) -> String { return "firmware.releaseServer.\(serial)" }
    private func checkedServerKey(_ serial: String) -> String { return "firmware.checkedServer.\(serial)" }
    private func checkOKKey(_ serial: String) -> String { return "firmware.checkOK.\(serial)" }

    private var currentServerKey: String? {
        return serverConfig.map { ServerKey.normalizedURL($0.url) }
    }
    var pendingKey: String { return "firmware.pending" }

    private func storedRelease(_ serial: String) -> FirmwareRelease? {
        guard let data = defaults.data(forKey: releaseKey(serial)) else { return nil }
        return try? JSONDecoder().decode(FirmwareRelease.self, from: data)
    }

    private func storeRelease(_ release: FirmwareRelease?, serial: String) {
        if let r = release, let data = try? JSONEncoder().encode(r) {
            defaults.set(data, forKey: releaseKey(serial))
        } else {
            defaults.removeObject(forKey: releaseKey(serial))
        }
    }

    /// Recomputes the status of the selected device from its last known version and the last release the server offered.
    func updateFirmwareStatus() {
        var new = FirmwareStatus.unknown
        if let card = selectedCard {
            new = FirmwarePolicy.status(device: firmwareVersion,
                                        release: storedRelease(card.serial),
                                        releaseServer: defaults.string(forKey: releaseServerKey(card.serial)),
                                        currentServer: currentServerKey,
                                        lastCheckOK: defaults.bool(forKey: checkOKKey(card.serial)))
        }
        if new != firmwareStatus { firmwareStatus = new }
    }

    // MARK: observing the device

    /// Called after every successful device info read (sync, persistent link, Update screen, reconnect).
    func firmwareObserved(serial: String, info: DeviceInfo, storage: StorageInfo?) {
        if serial == selectedSerial {
            let free = storage?.freeKB ?? info.storage?.freeKB
            firmwareModel.snapshot = FirmwareSnapshot(serial: serial, battery: info.battery,
                                                      recording: !RecordState(code: info.recState).isIdle,
                                                      wifiOn: info.wifiOn, usbOn: info.usbOn, freeKB: free, at: Date())
            firmwareModel.readError = nil
        }
        updateFirmwareStatus()
        guard !firmwareBusy else { return }
        resolvePendingInstall(serial: serial, version: info.version.flatMap { FirmwareVersion($0) })
        checkFirmware(force: false)
    }

    private func resolvePendingInstall(serial: String, version: FirmwareVersion?) {
        guard let data = defaults.data(forKey: pendingKey),
              let pending = try? JSONDecoder().decode(PendingInstall.self, from: data),
              let outcome = PendingInstallResolver.resolve(pending, serial: serial, deviceVersion: version, now: Date()) else { return }
        if let kept = PendingInstallResolver.afterOutcome(pending, outcome), let kept2 = try? JSONEncoder().encode(kept) {
            defaults.set(kept2, forKey: pendingKey)
        } else {
            defaults.removeObject(forKey: pendingKey)
        }
        switch outcome {
        case .updated(let v):
            log("Firmware: the pending update finished, device is on \(v)")
            firmwareModel.state = .done(v.description)
            firmwareAttention = true
        case .notFinished:
            log("Firmware: the pending update did not finish, device still on \(version.map { $0.description } ?? "?")")
            firmwareModel.state = .failed("The update didn't finish")
            firmwareAttention = true
        case .discard:
            log("Firmware: discarded a stale pending update")
        }
    }

    // MARK: server check

    /// Asks the server for the release that fits the selected device: at most every 6 hours unless forced.
    func checkFirmware(force: Bool, foreground: Bool = false) {
        guard firmwareCheckTask == nil, !firmwareBusy,
              let card = selectedCard, let version = firmwareVersion, let cfg = serverConfig else { return }
        let last = defaults.object(forKey: checkedKey(card.serial)) as? Date
        let attempt = defaults.object(forKey: attemptKey(card.serial)) as? Date
        let serverKey = ServerKey.normalizedURL(cfg.url)
        let otherServer = defaults.string(forKey: checkedServerKey(card.serial)) != serverKey
        let trigger: FirmwarePolicy.CheckTrigger = (force || otherServer) ? .forced : (foreground ? .foreground : .background)
        guard FirmwarePolicy.shouldCheck(lastChecked: last, lastAttempt: attempt, now: Date(), trigger: trigger) else { return }
        let serial = card.serial
        firmwareChecking = true
        defaults.set(Date(), forKey: attemptKey(serial))
        firmwareCheckTask = Task { [weak self] in
            do {
                let release = try await FirmwareCatalog(config: cfg).latest(serial: serial, version: version)
                guard let self = self else { return }
                if self.currentServerKey == serverKey {
                    self.storeRelease(release, serial: serial)
                    self.defaults.set(serverKey, forKey: self.releaseServerKey(serial))
                    self.defaults.set(serverKey, forKey: self.checkedServerKey(serial))
                    self.defaults.set(true, forKey: self.checkOKKey(serial))
                    self.defaults.set(Date(), forKey: self.checkedKey(serial))
                    self.updateFirmwareStatus()
                    self.log("Firmware check: device \(version), server offers \(release.map { $0.version.description } ?? "nothing") → \(String(describing: self.firmwareStatus))")
                }
            } catch {
                if !isCancellationError(error) {
                    self?.log("Firmware check failed: \(error.localizedDescription)")
                    if let me = self, me.currentServerKey == serverKey {
                        me.defaults.set(false, forKey: me.checkOKKey(serial))
                        me.defaults.set(serverKey, forKey: me.checkedServerKey(serial))
                        me.defaults.set(FirmwarePolicy.failedCheckStamp(now: Date()), forKey: me.checkedKey(serial))
                        me.updateFirmwareStatus()
                    }
                }
            }
            self?.firmwareCheckTask = nil
            self?.firmwareChecking = false
        }
    }

    /// App launch or return to the foreground: re-checks when the last attempt is older than 15 minutes.
    func recheckFirmwareOnForeground() {
        checkFirmware(force: false, foreground: true)
    }

    // MARK: Update screen

    func firmwarePhoneState() -> FirmwarePhoneState {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        let level = device.batteryLevel
        let charging = device.batteryState == .charging || device.batteryState == .full
        return FirmwarePhoneState(callActive: callMonitor.activeConnectedCount > 0,
                                  battery: level < 0 ? nil : Int((level * 100).rounded()),
                                  charging: charging)
    }

    func firmwareBlockers(_ release: FirmwareRelease) -> [FirmwareBlocker] {
        guard let snap = firmwareModel.snapshot, snap.serial == selectedSerial else { return [] }
        return FirmwarePolicy.preflight(preflightInput(snapshot: snap), release: release)
    }

    /// The one-line slot of the install sheet; re-evaluated on every call, so the next blocker replaces a resolved one.
    func firmwareSlot(_ release: FirmwareRelease) -> FirmwareSlot {
        let hasSnapshot = firmwareModel.snapshot?.serial == selectedSerial
        return FirmwareSlot.resolve(hasSnapshot: hasSnapshot, readFailed: firmwareModel.readError != nil,
                                    blockers: firmwareBlockers(release))
    }

    private func preflightInput(snapshot s: FirmwareSnapshot) -> FirmwarePreflightInput {
        let phone = firmwarePhoneState()
        return FirmwarePreflightInput(deviceBattery: s.battery, deviceRecording: s.recording,
                                      deviceFreeKB: s.freeKB, phoneCallActive: phone.callActive,
                                      phoneBattery: phone.battery, phoneCharging: phone.charging)
    }

    func firmwareScreenOpened() {
        firmwareScreenOpen = true
        firmwareAttention = false
        checkFirmware(force: true)
    }

    func firmwareScreenClosed() {
        firmwareScreenOpen = false
        switch firmwareModel.state {
        case .failed:
            var phase: FirmwarePhase?
            if let data = defaults.data(forKey: pendingKey),
               let stored = try? JSONDecoder().decode(PendingInstall.self, from: data) {
                phase = stored.phase
            }
            if !PendingInstallResolver.keepsRecordAfterRun(succeeded: false, phase: phase) {
                defaults.removeObject(forKey: pendingKey)
            }
            firmwareModel.state = .ready
        case .done, .verifying:
            firmwareModel.state = .ready
        case .pairing:
            if pairBusy { cancelPairing() }
            firmwareModel.state = .ready
        case .ready, .running:
            break
        }
        if !firmwareBusy { refreshFeatures() }
    }

    /// Reads the device so the Update screen can show what blocks the update. Keeps the link open while the screen is up.
    func refreshFirmwareSnapshot(maxAge: TimeInterval) async {
        guard !firmwareBusy, !firmwareRefreshing, !control.running, addTask == nil, addPhase == nil,
              !accessLimited, !pairBusy,
              let card = selectedCard, !selectedReleased else { return }
        if let at = firmwareModel.snapshot?.at, firmwareModel.snapshot?.serial == card.serial,
           Date().timeIntervalSince(at) < maxAge { return }
        firmwareRefreshing = true
        defer { firmwareRefreshing = false }
        await pausePersistentLoop()
        do {
            let s = session
            if !(s.isOpen && s.openPeripheralID == card.peripheralUUID) {
                do {
                    try await openLink(card, connectTimeout: 15, scan: false)
                } catch {
                    if isCancellationError(error) { throw error }
                    try await openLink(card, connectTimeout: 15, scan: true)
                }
            }
            s.resetForNewOperation(keepLink: true)
            let info = try await s.deviceInfo()
            let storage = try await readStorage(s, fallback: info)
            recordMeta(serial: card.serial, info: info, storage: storage)
        } catch {
            if !isCancellationError(error) {
                log("Update screen: device read failed: \(error.localizedDescription)")
                firmwareModel.readError = "The device isn't nearby"
            }
            await session.disconnect()
        }
        if !firmwareScreenOpen && !persistentWanted && !control.running { await session.disconnect() }
        startPersistentLoop()
    }

    // MARK: install

    func startFirmwareUpdate() {
        guard !firmwareBusy, !accessLimited, !pairBusy, let card = selectedCard, !selectedReleased,
              let release = firmwareStatus.release, let cfg = serverConfig else { return }
        switch firmwareModel.state {
        case .running, .done, .pairing, .verifying: return
        case .ready, .failed: break
        }
        // Checked again at install time, not only when the sheet opened.
        guard firmwareSlot(release).installEnabled else { return }
        firmwareBusy = true
        firmwareModel.state = .running(FirmwareProgress(phase: .downloading, fraction: 0, cancelable: true))
        firmwareTask = Task { [weak self] in
            await self?.runFirmwareUpdate(card: card, release: release, config: cfg)
        }
    }

    /// Only while downloading or sending the package; once the device checks or applies it there is no way back.
    func cancelFirmwareUpdate() {
        guard case .running(let p) = firmwareModel.state, p.cancelable else { return }
        log("Firmware: cancel requested")
        firmwareTask?.cancel()
    }

    private func setFirmwareProgress(_ p: FirmwareProgress) {
        guard firmwareBusy else { return }
        firmwareModel.state = .running(p)
    }

    private func savePendingInstall(release: FirmwareRelease, serial: String, phase: FirmwarePhase) {
        var p = PendingInstall(releaseId: release.id, toVersion: release.version, serial: serial, phase: phase, startedAt: Date())
        if phase == .restarting,
           let data = defaults.data(forKey: pendingKey),
           let old = try? JSONDecoder().decode(PendingInstall.self, from: data), old.releaseId == release.id, old.serial == serial {
            p.startedAt = old.startedAt
            p.restartedAt = Date()
        } else if phase == .restarting {
            p.restartedAt = Date()
        }
        if let data = try? JSONEncoder().encode(p) { defaults.set(data, forKey: pendingKey) }
    }

    private func reconnectForFirmware(card: PairedCard, attempt: Int) async throws -> DeviceInfo {
        try await openLink(card, connectTimeout: 10, scan: attempt % 3 == 0)
        let s = session
        let info = try await s.deviceInfo()
        recordMeta(serial: card.serial, info: info, storage: nil)
        return info
    }

    private func runFirmwareUpdate(card: PairedCard, release: FirmwareRelease, config: ServerConfig) async {
        let startedAt = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(startedAt) * 1000) }
        log("Firmware update started: \(release.id) → \(release.version), \(release.parts.count) part(s), \(release.totalBytes) B")
        UIApplication.shared.isIdleTimerDisabled = true
        var backgroundID = UIBackgroundTaskIdentifier.invalid
        backgroundID = UIApplication.shared.beginBackgroundTask(withName: "opencardmic.firmware") { [weak self] in
            self?.firmwareTask?.cancel()
            if backgroundID != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundID)
                backgroundID = .invalid
            }
        }
        var result = FirmwareUiState.ready
        var keepLink = false

        do {
            if control.running {
                requestStop(.firmware)
                await runTask?.value
            }
            await pausePersistentLoop()
            try Task.checkCancellation()

            let catalog = FirmwareCatalog(config: config)
            let total = release.totalBytes
            var files: [OtaTarget: URL] = [:]
            var finished = 0
            for part in release.parts {
                let base = finished
                files[part.target] = try await catalog.file(for: part, release: release) { [weak self] fraction in
                    let current = Int(fraction * Double(part.size))
                    Task { @MainActor in
                        self?.setFirmwareProgress(FirmwareProgress(phase: .downloading,
                                                                   fraction: FirmwareProgressMath.overall(completedBytes: base, currentBytes: current, totalBytes: total),
                                                                   cancelable: true))
                    }
                }
                finished += part.size
            }
            log("Firmware downloaded and verified after \(ms()) ms")
            try Task.checkCancellation()
            setFirmwareProgress(FirmwareProgress(phase: .installing, fraction: 0, cancelable: true))

            let s = session
            if !(s.isOpen && s.openPeripheralID == card.peripheralUUID) {
                try await openLink(card, connectTimeout: 20, scan: true)
            }
            s.resetForNewOperation(keepLink: true)
            let info = try await s.deviceInfo()
            let storage = try await readStorage(s, fallback: info)
            recordMeta(serial: card.serial, info: info, storage: storage)
            guard let startVersion = FirmwareVersion(info.version ?? "") else {
                throw SyncFailure("Couldn't read the device version")
            }
            let snapshot = FirmwareSnapshot(serial: card.serial, battery: info.battery,
                                            recording: !RecordState(code: info.recState).isIdle,
                                            wifiOn: info.wifiOn, usbOn: info.usbOn, freeKB: storage?.freeKB, at: Date())
            let blockers = FirmwarePolicy.preflight(preflightInput(snapshot: snapshot), release: release)
            if !blockers.isEmpty {
                log("Firmware: preflight blocked by \(blockers)")
                throw FirmwareBlockedError()
            }
            try Task.checkCancellation()

            // Not blockers: the app switches USB-disk mode and Wi-Fi off itself, as part of "Installing".
            let prepare = FirmwarePrepare(send: { frame, reply in try await s.firmwareExchange(frame, reply: reply) },
                                          log: { [weak self] message in self?.log(message) })
            try await prepare.run(usbOn: info.usbOn, wifiOn: info.wifiOn)
            try Task.checkCancellation()

            let hooks = FirmwareInstaller.Hooks(
                session: s,
                log: { [weak self] message in self?.log(message) },
                progress: { [weak self] p in self?.setFirmwareProgress(p) },
                persist: { [weak self] phase in self?.savePendingInstall(release: release, serial: card.serial, phase: phase) },
                reconnect: { [weak self] attempt in
                    guard let me = self else { throw CancellationError() }
                    return try await me.reconnectForFirmware(card: card, attempt: attempt)
                })
            let version = try await firmwareInstaller.install(release: release, files: files, startVersion: startVersion, hooks: hooks)
            result = .done(version.description)
            keepLink = true
            FirmwareCatalog.clearCache()
            log("Firmware update finished after \(ms()) ms: device is on \(version)")
        } catch is FirmwareBlockedError {
            result = .ready
        } catch where FirmwareNeedsPairing.isNeedsPairing(error) {
            // Before E6: a locked device drops F6/E6 silently. After E6: the device restarted and lost its RAM key,
            // so it is installed but locked. Either way the pairing prompt is already on the home screen, and the
            // pending-install record (kept below once E6 was sent) is resolved by the version check after pairing.
            log("Firmware update paused: the device is locked and needs pairing")
            result = FirmwareContinuation.failureIsSafe(pendingPhase: storedPendingPhase()) ? .ready : .pairing
        } catch {
            if isCancellationError(error) {
                log("Firmware update cancelled after \(ms()) ms")
                result = .ready
            } else {
                let text = FirmwareFailureText.make((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                log("Firmware update failed after \(ms()) ms: \(error.localizedDescription)")
                // After the apply trigger the outcome is unknown until a fresh read: no "still on vX", no retry.
                result = FirmwareContinuation.failureIsSafe(pendingPhase: storedPendingPhase()) ? .failed(text) : .verifying
            }
        }

        var succeeded = false
        if case .done = result { succeeded = true }
        var storedPhase: FirmwarePhase?
        if let data = defaults.data(forKey: pendingKey), let stored = try? JSONDecoder().decode(PendingInstall.self, from: data) {
            storedPhase = stored.phase
        }
        if !PendingInstallResolver.keepsRecordAfterRun(succeeded: succeeded, phase: storedPhase) {
            defaults.removeObject(forKey: pendingKey)
        }
        if !keepLink { await session.disconnect() }
        UIApplication.shared.isIdleTimerDisabled = false
        if backgroundID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundID)
            backgroundID = .invalid
        }
        firmwareModel.state = result
        firmwareBusy = false
        firmwareTask = nil
        updateFirmwareStatus()
        refreshFeatures()
        if case .done = result { autoSyncNow() }
        if case .pairing = result {
            // Begin a real pairing attempt before the sheet shows live progress.
            pairDevice(context: .firmwareInstalled)
            if !pairBusy { firmwareModel.state = .ready }
        }
        if case .ready = result, accessLimited {
            // Locked before anything was applied: ordinary pairing on the limited Home.
            pairingContext = .normal
            pairingPhase = .intro
            pairingPresented = true
        }
    }

    private func storedPendingPhase() -> FirmwarePhase? {
        guard let data = defaults.data(forKey: pendingKey),
              let stored = try? JSONDecoder().decode(PendingInstall.self, from: data) else { return nil }
        return stored.phase
    }
}
