import Foundation
import SwiftUI

// Pairing as a sheet. The device only pairs after its button was pressed five times (A8 reports the presses); the
// phase shown is derived from those reports. Closing the sheet while an attempt runs cancels the attempt, and a
// cancelled attempt can never publish a result (every update checks `pairToken`).

@MainActor
extension SyncController {
    var pendingInstall: PendingInstall? {
        guard let data = defaults.data(forKey: pendingKey) else { return nil }
        return try? JSONDecoder().decode(PendingInstall.self, from: data)
    }

    func storePendingInstall(_ p: PendingInstall?) {
        if let p = p, let data = try? JSONEncoder().encode(p) {
            defaults.set(data, forKey: pendingKey)
        } else {
            defaults.removeObject(forKey: pendingKey)
        }
        updateFirmwareStatus()
    }

    /// The device restarted after the firmware apply trigger and is locked: the pairing step is "Update installed".
    var awaitingFirmwarePairing: Bool {
        guard let serial = selectedSerial else { return false }
        return FirmwareContinuation.isAwaitingPairing(pending: pendingInstall, serial: serial, now: Date())
    }

    /// A lock report belongs to the device the session was connecting to. Reports for any other device (adding a
    /// device, a stale session) never change the selected device's state.
    func lockReported(serial: String?, status: CardLockStatus) {
        guard serial == nil || serial == selectedSerial else { return }
        cardLock = status
    }

    /// A read of opcode 24 from a connection to a paired device lands in the stored record at once.
    func deviceInfoRead(serial: String?, info: DeviceInfo) {
        guard let serial = serial, pairedCards.contains(where: { $0.serial == serial }) else { return }
        recordMeta(serial: serial, info: info, storage: nil)
        liveRecordFromRead(serial: serial, recordState: info.recState)
    }

    func cardLockChanged(from old: CardLockStatus) {
        let new = cardLock
        guard old != new else { return }
        // The version cached before a lock (or an update) is stale: status is recomputed with it unknown.
        updateFirmwareStatus()
        if new == .unlocked {
            if !pairBusy && pairingPhase != .success { pairingPresented = false }
            return
        }
        let suppressed = firmwareBusy || pairBusy
        guard PairingFlow.shouldPresent(old: old, new: new, suppressed: suppressed) else { return }
        if awaitingFirmwarePairing {
            pairingContext = .firmwareInstalled
            pairingPresented = true
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard let me = self, me.accessLimited, !me.pairBusy, me.pairingPresented else { return }
                me.requestPairing(source: .firmwareInstalled, context: .firmwareInstalled)
            }
        } else {
            pairingContext = .normal
            pairingPhase = .intro
            pairingPresented = true
            requestPairing(source: .lockDetected, context: .normal)
        }
    }

    /// Home's "Pair": reopens the sheet and starts the attempt (the tap is the consent). After a firmware install the
    /// attempt starts at once (nothing to introduce).
    func presentPairing() {
        guard accessLimited else { return }
        if pairBusy {
            pairingPresented = true
            return
        }
        let context: PairingContext = awaitingFirmwarePairing ? .firmwareInstalled : .normal
        pairingContext = context
        pairingPhase = .intro
        pairingPresented = true
        requestPairing(source: .userPair, context: context)
    }

    /// Close, drag away or Done. An active attempt is cancelled first, and the request goes with it: this runs before the
    /// sheet is removed, so nothing can reopen it for a request that is already served.
    func pairingSheetDismissed() {
        pairingRequests.clear()
        if pairBusy { cancelPairing() }
        pairingPresented = false
        pairingPhase = .intro
    }

    /// "Pair this device" / "Try Again": the user asked for it.
    func pairDevice(context: PairingContext? = nil, source: PairingSource = .userPair) {
        requestPairing(source: source, context: context)
    }

    /// Records the consent for one attempt on the selected device and serves it. Only this controller starts a pairing;
    /// a view appearing never does.
    func requestPairing(source: PairingSource, context: PairingContext? = nil) {
        if UIFixture.active { return }
        guard let serial = selectedSerial else { return }
        let ctx = context ?? (awaitingFirmwarePairing ? .firmwareInstalled : .normal)
        pairingContext = ctx
        let request = pairingRequests.open(serial: serial, source: source, context: ctx)
        log("Pairing requested: source \(source.rawValue), request \(request.id)")
        servePairingRequest()
    }

    /// Starts the pending request when nothing else owns the link. An add, a lock check or a sync that found the lock hand
    /// over to it when they end; any other reason it cannot run shows a retry state instead of a sheet that waits on nothing.
    func servePairingRequest() {
        if UIFixture.active { return }
        guard pairingRequests.pending != nil else { return }
        if addTask != nil || probing || control.running { return }
        if pairBusy {
            pairingRequests.clear()
            log("Pairing request ignored: an attempt is already running")
            return
        }
        let request: PairingRequest
        switch pairingRequests.consume(selectedSerial: selectedSerial, lock: cardLock) {
        case .none:
            return
        case .wrongDevice(let r):
            log("Pairing request \(r.id) dropped: it was for another device")
            return
        case .stale(let r):
            log("Pairing request \(r.id) dropped: the device is already unlocked")
            return
        case .start(let r):
            request = r
        }
        guard !diagnosticBusy, !firmwareBusy, let card = selectedCard, !selectedReleased else {
            log("Pairing unavailable (request \(request.id)): needs an idle app and a device that isn't released")
            if pairingPresented { pairingPhase = .busy }
            return
        }
        startPairingAttempt(request, card: card)
    }

    private func startPairingAttempt(_ request: PairingRequest, card: PairedCard) {
        if UIFixture.active { return }
        let ctx = request.context
        pairToken += 1
        let token = pairToken
        pairBusy = true
        pairingPhase = PairingFlow.phase(forPresses: nil)
        lastPairPresses = nil
        log("Pairing attempt \(request.id) starts (source \(request.source.rawValue))")
        let previous = pairTask
        pairTask = Task { [weak self] in
            await previous?.value
            guard let self = self, token == self.pairToken else { return }
            let acquired = await self.deviceLease.acquire(.pair, timeout: 20, waitForSame: true, onPreempt: { [weak self] _ in
                self?.cancelPairing()
            })
            guard token == self.pairToken else {
                self.deviceLease.release(acquired)
                return
            }
            guard let lease = acquired else {
                self.log("Pairing attempt \(request.id) unavailable: the device link is in use")
                self.pairBusy = false
                self.pairTask = nil
                self.pairingPhase = .busy
                self.startPersistentLoop()
                return
            }
            self.pairLease = lease
            await self.pausePersistentLoop()
            guard token == self.pairToken else { return }
            let s = self.session
            var failure: CardLockStatus?
            var failed = false
            do {
                try Task.checkCancellation()
                if request.source == .lockDetected && self.cardLock == .unlocked {
                    self.log("Pairing attempt \(request.id) dropped before disconnecting: the device is already unlocked")
                    self.pairBusy = false
                    self.pairTask = nil
                    self.releasePairLease()
                    self.pairingPhase = .intro
                    self.startPersistentLoop()
                    return
                }
                if s.isOpen { await s.disconnect(reason: "pairing attempt \(request.id) starts on a fresh link") }
                // Pairing is a parameter of this one connection, never state left on a session that may be replaced.
                try await self.openLink(card, connectTimeout: 20, scan: false, allowPairing: true, onPairProgress: { [weak self] status in
                    guard let self = self, token == self.pairToken else { return }
                    self.pairingPhase = PairingFlow.advance(self.pairingPhase, with: status)
                    if self.pairingPresented, AppHaptics.pressIncreased(previous: self.lastPairPresses, now: status.presses) {
                        self.appHaptic(.tick)
                    }
                    self.lastPairPresses = status.presses
                })
                guard token == self.pairToken else { return }
                self.log("Device paired")
                await s.playCue(.pairingSucceeded)
                await self.afterPairing(card: card, context: ctx)
                if !self.persistentWanted { await s.disconnect(reason: "pairing attempt \(request.id) finished") }
            } catch {
                guard token == self.pairToken, !isCancellationError(error) else { return }
                failure = (error as? CardLockFailure)?.status
                failed = true
                self.log("Pairing failed: \(error.localizedDescription)")
                await s.disconnect(reason: "pairing attempt \(request.id) failed")
            }
            guard token == self.pairToken else { return }
            self.pairBusy = false
            self.pairTask = nil
            self.releasePairLease()
            if failed {
                self.pairingPhase = PairingFlow.phase(afterFailure: failure)
                if self.pairingPresented { self.appHaptic(.error) }
            } else if ctx == .normal {
                self.pairingPhase = .success
                if self.pairingPresented { self.appHaptic(.success) }
            } else {
                self.pairingPresented = false
                self.pairingPhase = .intro
                // A multi-part release restarted between parts: continue with the parts that were never triggered.
                if let p = self.pendingInstall, p.hasPartsLeft { self.startFirmwareUpdate(resume: p) }
            }
            self.startPersistentLoop()
            if !self.cardLock.isLocked { self.autoSyncNow() }
        }
    }

    /// The handshake's version read has already landed in `cardMeta` (`onDeviceInfo`), and a pending install was
    /// resolved against it there. All that is left is the sheet state when that gave no verdict.
    private func afterPairing(card: PairedCard, context: PairingContext) async {
        guard context == .firmwareInstalled else { return }
        switch firmwareModel.state {
        case .done, .failed:
            break
        default:
            firmwareModel.state = .verifying
            firmwareAttention = true
        }
    }

    func releasePairLease() {
        deviceLease.release(pairLease)
        pairLease = nil
    }

    /// Cancels a running attempt through the supported path: pending waits fail, the link is cut, and nothing the
    /// cancelled work still reports is applied. The device lease is held until the disconnect is confirmed, so a retry
    /// started right after waits for the link to be gone.
    func cancelPairing() {
        pairingRequests.clear()
        guard pairBusy else { return }
        pairToken += 1
        pairTask?.cancel()
        let s = cachedSession
        s?.cancelPendingWaits()
        s?.allowPairing = false
        s?.onPairProgress = nil
        pairBusy = false
        let lease = pairLease
        pairLease = nil
        pairingPhase = .intro
        log("Pairing cancelled")
        Task { [weak self] in
            await s?.disconnect(reason: "pairing cancelled")
            self?.deviceLease.release(lease)
            self?.startPersistentLoop()
        }
    }
}
