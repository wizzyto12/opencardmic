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
        guard let leaseToken = deviceLease.tryAcquire(.pair) else {
            log("Pairing unavailable: the device link is in use")
            return
        }
        pairLease = leaseToken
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
                // Pairing is a parameter of this one connection, never state left on a session that may be replaced.
                try await self.openLink(card, connectTimeout: 20, scan: false, allowPairing: true, onPairProgress: { [weak self] n in
                    guard let self = self, token == self.pairToken else { return }
                    self.pairingPhase = PairingFlow.phase(forPresses: n)
                })
                guard token == self.pairToken else { return }
                self.log("Device paired")
                await self.afterPairing(card: card, context: ctx)
                if !self.persistentWanted { await s.disconnect() }
            } catch {
                guard token == self.pairToken, !isCancellationError(error) else { return }
                failure = (error as? CardLockFailure)?.status
                failed = true
                self.log("Pairing failed: \(error.localizedDescription)")
                await s.disconnect()
            }
            guard token == self.pairToken else { return }
            self.pairBusy = false
            self.pairTask = nil
            self.releasePairLease()
            if failed {
                self.pairingPhase = PairingFlow.phase(afterFailure: failure)
            } else if ctx == .normal {
                self.pairingPhase = .success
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
        releasePairLease()
        pairingPhase = .intro
        log("Pairing cancelled")
        Task { [weak self] in
            await s?.disconnect()
            self?.startPersistentLoop()
        }
    }
}
