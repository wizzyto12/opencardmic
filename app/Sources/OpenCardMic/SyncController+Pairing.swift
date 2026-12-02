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

    /// The device restarted after the firmware apply trigger and is locked: the pairing step is "Update installed".
    var awaitingFirmwarePairing: Bool {
        guard let serial = selectedSerial else { return false }
        return FirmwareContinuation.isAwaitingPairing(pending: pendingInstall, serial: serial, now: Date())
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
                guard let me = self, me.accessLimited, !me.pairBusy else { return }
                me.pairDevice(context: .firmwareInstalled)
            }
        } else {
            pairingContext = .normal
            pairingPhase = .intro
            pairingPresented = true
        }
    }

    /// Home's "Pair": reopens the sheet. After a firmware install the attempt starts at once (nothing to introduce).
    func presentPairing() {
        guard accessLimited else { return }
        if pairBusy {
            pairingPresented = true
            return
        }
        if awaitingFirmwarePairing {
            pairingContext = .firmwareInstalled
            pairingPresented = true
            pairDevice(context: .firmwareInstalled)
        } else {
            pairingContext = .normal
            pairingPhase = .intro
            pairingPresented = true
        }
    }

    /// Close, drag away or Done. An active attempt is cancelled first.
    func pairingSheetDismissed() {
        if pairBusy { cancelPairing() }
        pairingPresented = false
        pairingPhase = .intro
    }

    /// "Pair this device": the only place a key is ever generated. Opens one connection with pairing allowed; the
    /// unlock step waits for the five presses, then stores a new key and sends it with A5.
    func pairDevice(context: PairingContext? = nil) {
        guard !pairBusy, !diagnosticBusy, !control.running, !firmwareBusy, addTask == nil,
              let card = selectedCard, !selectedReleased else {
            log("Pairing unavailable: needs an idle app and a device that isn't released")
            return
        }
        let ctx = context ?? (awaitingFirmwarePairing ? .firmwareInstalled : .normal)
        pairingContext = ctx
        pairToken += 1
        let token = pairToken
        pairBusy = true
        pairingPhase = PairingFlow.phase(forPresses: nil)
        let previous = pairTask
        pairTask = Task { [weak self] in
            await previous?.value
            guard let self = self, token == self.pairToken else { return }
            await self.pausePersistentLoop()
            guard token == self.pairToken else { return }
            let s = self.session
            var failure: CardLockStatus?
            var failed = false
            do {
                try Task.checkCancellation()
                if s.isOpen { await s.disconnect() }
                s.allowPairing = true
                s.onPairProgress = { [weak self] n in
                    guard let self = self, token == self.pairToken else { return }
                    self.pairingPhase = PairingFlow.phase(forPresses: n)
                }
                try await self.openLink(card, connectTimeout: 20, scan: false)
                guard token == self.pairToken else { return }
                self.log("Device paired")
                await self.afterPairing(card: card, context: ctx)
                if !self.persistentWanted { await s.disconnect() }
            } catch {
                s.allowPairing = false
                s.onPairProgress = nil
                guard token == self.pairToken, !isCancellationError(error) else { return }
                failure = (error as? CardLockFailure)?.status
                failed = true
                self.log("Pairing failed: \(error.localizedDescription)")
                await s.disconnect()
            }
            s.allowPairing = false
            s.onPairProgress = nil
            guard token == self.pairToken else { return }
            self.pairBusy = false
            self.pairTask = nil
            if failed {
                self.pairingPhase = PairingFlow.phase(afterFailure: failure)
            } else if ctx == .normal {
                self.pairingPhase = .success
            } else {
                self.pairingPresented = false
                self.pairingPhase = .intro
            }
            self.startPersistentLoop()
            if self.cardLock == .unlocked { self.autoSyncNow() }
        }
    }

    /// A firmware install that was waiting for its version check (24 was dropped while locked) is resolved now.
    /// After an install the sheet never reports success from the pairing alone: only the read version decides.
    private func afterPairing(card: PairedCard, context: PairingContext) async {
        guard pendingInstall != nil || context == .firmwareInstalled else { return }
        if let info = try? await session.deviceInfo() {
            firmwareObserved(serial: card.serial, info: info, storage: nil)
        }
        guard context == .firmwareInstalled else { return }
        switch firmwareModel.state {
        case .done, .failed:
            break
        default:
            firmwareModel.state = .verifying
            firmwareAttention = true
        }
    }

    /// Cancels a running attempt through the supported path: pending waits fail, the link is cut, and nothing the
    /// cancelled work still reports is applied.
    func cancelPairing() {
        guard pairBusy else { return }
        pairToken += 1
        pairTask?.cancel()
        let s = cachedSession
        s?.cancelPendingWaits()
        s?.allowPairing = false
        s?.onPairProgress = nil
        pairBusy = false
        pairingPhase = .intro
        log("Pairing cancelled")
        Task { [weak self] in
            await s?.disconnect()
            self?.startPersistentLoop()
        }
    }
}
