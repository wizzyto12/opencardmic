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

    /// Unknown (nil) while the device is locked or its install is unresolved: the cached version is stale then.
    var firmwareVersion: FirmwareVersion? {
        guard let serial = selectedSerial else { return nil }
        return FirmwareVersionTrust.trusted(cached: selectedMeta?.firmware.flatMap { FirmwareVersion($0) },
                                            lock: cardLock, pending: pendingInstall, serial: serial)
    }

    private func releaseKey(_ serial: String) -> String { return "firmware.release.\(serial)" }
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
        if UIFixture.active { return }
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

    /// Applies the outcome of a pending-install verdict that came from a read that already landed in `cardMeta`.
    func applyInstallOutcome(_ outcome: PendingInstallOutcome, version: FirmwareVersion?) {
        switch outcome {
        case .updated(let v):
            log("Firmware: the pending update finished, device is on \(v)")
            firmwareModel.state = .done(v.description)
            firmwareAttention = true
            if let serial = selectedSerial { OtaCleanupFlags(defaults: defaults).clear(serial: serial) }
            Task { [weak self] in await self?.firmwareVerdict(success: true) }
        case .notFinished:
            log("Firmware: the pending update did not finish, device still on \(version.map { $0.description } ?? "?")")
            firmwareModel.state = .failed("The update didn't finish")
            firmwareAttention = true
            Task { [weak self] in await self?.firmwareVerdict(success: false) }
        case .discard:
            log("Firmware: discarded a stale pending update")
        }
    }

    // MARK: server check

    /// Asks the server for the release that fits the selected device. Automatic triggers (app open, foreground, Home, the
    /// device screens) are skipped when the last attempt was under a minute ago; an explicit request always runs. A device
    /// read made by the call handling never triggers it.
    func checkFirmware(_ trigger: FirmwarePolicy.CheckTrigger) {
        if UIFixture.active { return }
        guard FirmwarePolicy.mayCheck(trigger: trigger, background: appPhase == .background) else { return }
        guard firmwareCheckTask == nil, !firmwareBusy,
              let card = selectedCard, let version = firmwareVersion, let cfg = serverConfig else { return }
        let attempt = defaults.object(forKey: attemptKey(card.serial)) as? Date
        let serverKey = ServerKey.normalizedURL(cfg.url)
        let otherServer = defaults.string(forKey: checkedServerKey(card.serial)) != serverKey
        guard FirmwarePolicy.shouldCheck(lastAttempt: attempt, now: Date(), trigger: otherServer ? .explicit : trigger) else { return }
        let serial = card.serial
        meter.noteRequest(.firmware)
        firmwareChecking = true
        firmwareCheckFailed = false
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
                    self.firmwareCheckFailed = false
                    self.updateFirmwareStatus()
                    self.log("Firmware check: device \(version), server offers \(release.map { $0.version.description } ?? "nothing") → \(String(describing: self.firmwareStatus))")
                }
            } catch {
                if !isCancellationError(error) {
                    self?.log("Firmware check failed: \(error.localizedDescription)")
                    if let me = self, me.currentServerKey == serverKey {
                        me.defaults.set(false, forKey: me.checkOKKey(serial))
                        me.firmwareCheckFailed = true
                        me.defaults.set(serverKey, forKey: me.checkedServerKey(serial))
                        me.updateFirmwareStatus()
                    }
                }
            }
            self?.firmwareCheckTask = nil
            self?.firmwareChecking = false
        }
    }

    /// Home appeared or the app came to the foreground: asks the server again (duplicate calls within a minute are skipped).
    func recheckFirmwareOnForeground() {
        checkFirmware(.appeared)
    }

    // MARK: Update screen

    func firmwarePhoneState() -> FirmwarePhoneState {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        let level = device.batteryLevel
        let charging = device.batteryState == .charging || device.batteryState == .full
        return FirmwarePhoneState(callActive: callMonitor.activeCallCount > 0,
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
        checkFirmware(.explicit)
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
        updateFirmwareStatus()
        if !firmwareBusy { refreshFeatures() }
    }

    /// Reads the device so the Update screen can show what blocks the update. Keeps the link open while the screen is up.
    func refreshFirmwareSnapshot(maxAge: TimeInterval) async {
        if UIFixture.active { return }
        guard !firmwareBusy, !control.running, addTask == nil, addPhase == nil,
              !accessLimited, !pairBusy,
              let card = selectedCard, !selectedReleased else { return }
        if let at = firmwareModel.snapshot?.at, firmwareModel.snapshot?.serial == card.serial,
           Date().timeIntervalSince(at) < maxAge { return }
        guard let leaseToken = deviceLease.tryAcquire(.snapshot) else { return }
        defer { deviceLease.release(leaseToken) }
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

    /// Starts the install, or with `resume` continues a multi-part release after the device restarted into pairing:
    /// the parts whose apply trigger was already sent are skipped.
    func startFirmwareUpdate(resume pending: PendingInstall? = nil) {
        guard !firmwareBusy, !accessLimited, !pairBusy, let card = selectedCard, !selectedReleased,
              let cfg = serverConfig else { return }
        let release: FirmwareRelease
        var startPart = 0
        if let p = pending {
            guard p.serial == card.serial, let r = storedRelease(card.serial), r.id == p.releaseId,
                  r.parts.count == p.totalParts, p.doneParts < r.parts.count else { return }
            release = r
            startPart = p.doneParts
        } else {
            guard let r = firmwareStatus.release else { return }
            switch firmwareModel.state {
            case .running, .done, .pairing, .verifying: return
            case .ready, .failed: break
            }
            // Checked again at install time, not only when the sheet opened.
            guard firmwareSlot(r).installEnabled else { return }
            release = r
        }
        firmwareBusy = true
        firmwareModel.state = .running(FirmwareProgress(phase: .downloading, fraction: 0, cancelable: true))
        firmwareTask = Task { [weak self] in
            await self?.runFirmwareUpdate(card: card, release: release, config: cfg, startPart: startPart)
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
        // Progress ticks hop to the main actor one by one and can land slightly out of order: never move the bar back.
        if case .running(let cur) = firmwareModel.state, cur.phase == p.phase, cur.fraction - p.fraction > 0, cur.fraction - p.fraction <= 0.02 { return }
        firmwareModel.state = .running(p)
    }

    private func savePendingInstall(release: FirmwareRelease, serial: String, phase: FirmwarePhase, doneParts: Int) {
        var p = PendingInstall(releaseId: release.id, toVersion: release.version, serial: serial, phase: phase, startedAt: Date(),
                               doneParts: doneParts, totalParts: release.parts.count)
        if phase == .restarting,
           let data = defaults.data(forKey: pendingKey),
           let old = try? JSONDecoder().decode(PendingInstall.self, from: data), old.releaseId == release.id, old.serial == serial {
            p.startedAt = old.startedAt
            p.restartedAt = Date()
        } else if phase == .restarting {
            p.restartedAt = Date()
        }
        if let data = try? JSONEncoder().encode(p) { defaults.set(data, forKey: pendingKey) }
        updateFirmwareStatus()
    }

    private func reconnectForFirmware(card: PairedCard, attempt: Int) async throws -> DeviceInfo {
        // Scanning starts at once: after the restart the old connection handle may be useless, and the device is found
        // as soon as it advertises. The ceiling (applyWindow / reconnectWindow) stays at 90 / 120 s.
        try await openLink(card, connectTimeout: 10, scan: true)
        let s = session
        let info = try await s.deviceInfo()
        recordMeta(serial: card.serial, info: info, storage: nil)
        return info
    }

    private func runFirmwareUpdate(card: PairedCard, release: FirmwareRelease, config: ServerConfig, startPart: Int) async {
        let startedAt = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(startedAt) * 1000) }
        log("Firmware update started: \(release.id) → \(release.version), \(release.parts.count) part(s), \(release.totalBytes) B")
        UIApplication.shared.isIdleTimerDisabled = true
        var backgroundID = UIBackgroundTaskIdentifier.invalid
        backgroundID = UIApplication.shared.beginBackgroundTask(withName: "opencardmic.firmware") { [weak self] in
            // Never cancel between the final verification and the apply trigger: the UI says it cannot be cancelled.
            if case .running(let p)? = self?.firmwareModel.state, p.cancelable {
                self?.firmwareTask?.cancel()
            } else {
                self?.log("Firmware: background time ran out in a phase that cannot be cancelled")
            }
            if backgroundID != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundID)
                backgroundID = .invalid
            }
        }
        var result = FirmwareUiState.ready
        var keepLink = false
        var leaseToken: DeviceLease.Token?

        do {
            if control.running {
                requestStop(.firmware)
                await runTask?.value
            }
            guard let acquired = await deviceLease.acquire(.firmware, timeout: 20) else {
                throw SyncFailure("The device is busy. Try again in a moment.")
            }
            leaseToken = acquired
            await pausePersistentLoop()
            try Task.checkCancellation()

            let catalog = FirmwareCatalog(config: config)
            let total = release.totalBytes
            var files: [OtaTarget: URL] = [:]
            var finished = release.parts.prefix(startPart).reduce(0) { $0 + $1.size }
            for (partIndex, part) in release.parts.enumerated() where partIndex >= startPart {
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
                persist: { [weak self] phase, done in
                    // `.restarting` is persisted right before E6: remember the time for the restart quiet period.
                    if phase == .restarting { self?.noteE6Sent(card.serial) }
                    self?.savePendingInstall(release: release, serial: card.serial, phase: phase, doneParts: done)
                },
                reconnect: { [weak self] attempt in
                    guard let me = self else { throw CancellationError() }
                    return try await me.reconnectForFirmware(card: card, attempt: attempt)
                })
            let version = try await firmwareInstaller.install(release: release, files: files, startVersion: startVersion, startPart: startPart, hooks: hooks)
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
        if case .failed = result, cachedSession?.isOpen == true { await firmwareVerdict(success: false) }
        if !keepLink { await session.disconnect() }
        UIApplication.shared.isIdleTimerDisabled = false
        if backgroundID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundID)
            backgroundID = .invalid
        }
        deviceLease.release(leaseToken)
        firmwareModel.state = result
        firmwareBusy = false
        firmwareTask = nil
        if case .done = result {
            if let serial = selectedSerial { OtaCleanupFlags(defaults: defaults).clear(serial: serial) }
            await firmwareVerdict(success: true)
        }
        updateFirmwareStatus()
        refreshFeatures()
        if case .done = result { autoSyncNow() }
        if case .pairing = result {
            // Begin a real pairing attempt before the sheet shows live progress.
            pairDevice(context: .firmwareInstalled, source: .firmwareInstalled)
            if !pairBusy { firmwareModel.state = .ready }
        }
        if case .ready = result, accessLimited {
            // Locked before anything was applied: ordinary pairing on the limited Home.
            pairingContext = .normal
            pairingPhase = .intro
            pairingPresented = true
            requestPairing(source: .lockDetected, context: .normal)
        }
    }

    private func storedPendingPhase() -> FirmwarePhase? {
        guard let data = defaults.data(forKey: pendingKey),
              let stored = try? JSONDecoder().decode(PendingInstall.self, from: data) else { return nil }
        return stored.phase
    }
}
