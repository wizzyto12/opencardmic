import Foundation
import UIKit

extension SyncController {
    private var liveSerial: String? {
        let serial = cachedSession?.targetSerial ?? selectedSerial
        return pairedCards.contains(where: { $0.serial == serial }) ? serial : nil
    }

    /// An unsolicited frame from the card lands in the stored record and the published state at once. The session still
    /// hands the same frame to a request that waits for it.
    func liveFrame(_ frame: CardPush) {
        guard !UIFixture.active, let serial = liveSerial else { return }
        let now = Date()
        switch frame {
        case .record(let report):
            setLiveRecording(serial, LiveTelemetry.recording(previous: liveRecording[serial], report: report, now: now))
        case .heartbeat(_, let code):
            applyLiveMeta(serial, frame, now: now)
            setLiveRecording(serial, LiveTelemetry.recording(previous: liveRecording[serial], code: code, now: now))
        case .battery, .usb:
            applyLiveMeta(serial, frame, now: now)
        }
    }

    private func applyLiveMeta(_ serial: String, _ frame: CardPush, now: Date) {
        let old = cardMeta[serial]
        let new = LiveTelemetry.apply(old, frame, now: now)
        let changed = LiveTelemetry.visiblyChanged(old, new)
        if case .heartbeat = frame, !changed, let at = old?.batteryAt, now.timeIntervalSince(at) < 30 { return }
        cardMeta[serial] = new
        if changed { saveMeta() }
        if case .battery(_, let charging?) = frame { chargeMemory.note(charging: charging, at: now) }
        if let level = new.battery {
            feedBattery(serial: serial, level: level, charging: new.charging ?? false, usb: new.usb ?? false)
        }
    }

    private func setLiveRecording(_ serial: String, _ new: LiveRecording?) {
        let old = liveRecording[serial]
        guard old != new else { return }
        liveRecording[serial] = new
        if LiveTelemetry.recordingEnded(previous: old, now: new) {
            statusStorageDue = true
            statusReadSoon()
        }
    }

    func liveRecordFromRead(serial: String, recordState: Int) {
        guard !UIFixture.active else { return }
        setLiveRecording(serial, LiveTelemetry.recording(previous: liveRecording[serial], code: recordState, now: Date()))
    }

    // MARK: status reads

    /// While the app is in the foreground: connect to the selected device when no link is open, read 24 + E8 once on open
    /// or return, then only a slow safety read of 24 every 5 minutes (the card pushes the rest). Stops in the background
    /// (a link that nothing else wants is dropped then).
    func startStatusLoop() {
        guard !UIFixture.active, statusTask == nil, appPhase != .background else { return }
        statusTask = Task { [weak self] in
            var openRead = true
            while !Task.isCancelled {
                guard let me = self else { return }
                if await me.statusTick(force: openRead, afterConnect: openRead) { openRead = false }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    func stopStatusLoop() {
        statusTask?.cancel()
        statusTask = nil
        statusOpTask?.cancel()
        guard appPhase == .background, !persistentWanted else { return }
        dropLinkSoon()
    }

    func statusReadSoon() {
        guard !UIFixture.active, appPhase != .background else { return }
        Task { [weak self] in await self?.statusTick(force: true, afterConnect: true) }
    }

    /// A sync asks for the link while a status read or connect holds it: the status work stops and the sync starts after.
    func yieldStatus(then start: @escaping () -> Void) {
        statusOpTask?.cancel()
        cachedSession?.cancelPendingWaits()
        Task { [weak self] in
            for _ in 0..<60 {
                guard let me = self else { return }
                if me.deviceLease.isFree { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if self?.deviceLease.isFree == true { start() }
        }
    }

    private func statusInputs(_ card: PairedCard, linkOpen: Bool) -> StatusPolicy.Inputs {
        let busy = control.running || addTask != nil || firmwareBusy || pairBusy || probing || diagnosticBusy
            || callEvaluating || liveActive || callMonitor.activeCallCount > 0
        return StatusPolicy.Inputs(foreground: appPhase == .active, hasCard: true, released: releasedSerials.contains(card.serial),
                                   locked: cardLock.isLocked, bluetoothReady: bluetooth == .ready, leaseFree: deviceLease.isFree,
                                   busy: busy, linkOpen: linkOpen, persistentWanted: persistentWanted, stuck: deviceStuck)
    }

    @discardableResult
    func statusTick(force: Bool, afterConnect: Bool) async -> Bool {
        if UIFixture.active || statusOpTask != nil { return false }
        guard let card = selectedCard else { return false }
        let now = Date()
        let s = cachedSession
        let linkOpen = s?.isOpen == true && s?.openPeripheralID == card.peripheralUUID
        if !linkOpen, !liveRecording.isEmpty { liveRecording = [:] }
        let action = StatusPolicy.decide(statusInputs(card, linkOpen: linkOpen), lastConnectAttempt: lastStatusConnectAttempt,
                                         failures: statusConnectFailures, now: now)
        switch action {
        case .none: return false
        case .read: guard force || StatusPolicy.readDue(last: lastStatusRead, now: now) else { return false }
        case .connectThenRead: break
        }
        guard let token = deviceLease.tryAcquire(.status, onPreempt: { [weak self] _ in
            self?.statusOpTask?.cancel()
            self?.cachedSession?.cancelPendingWaits()
        }) else { return false }
        let connect = action == .connectThenRead
        let op = Task { [weak self] in
            guard let me = self else { return }
            await me.statusOperation(card: card, connect: connect, afterConnect: afterConnect)
        }
        statusOpTask = op
        await op.value
        statusOpTask = nil
        deviceLease.release(token)
        return true
    }

    private func statusOperation(card: PairedCard, connect: Bool, afterConnect: Bool) async {
        let serial = card.serial
        var connected = afterConnect
        if connect {
            lastStatusConnectAttempt = Date()
            let savedProblem = linkProblem
            do {
                try await openLink(card, connectTimeout: 15, scan: false)
                statusConnectFailures = 0
                connected = true
                log("Device connected for status")
                linkConnected()
            } catch {
                linkProblem = savedProblem
                if !isCancellationError(error) {
                    statusConnectFailures += 1
                    log("Status connect failed: \(error.localizedDescription)")
                }
                await cachedSession?.disconnect()
                return
            }
        }
        guard let s = cachedSession, s.isOpen, !cardLock.isLocked, !Task.isCancelled else { return }
        do {
            _ = try await s.deviceInfo()
            lastStatusRead = Date()
            let due = StatusPolicy.shouldReadStorage(lastStorage: cardMeta[serial]?.storage?.at, recordingEnded: statusStorageDue,
                                                     afterConnect: connected, now: Date())
            if due, let st = try await s.storageInfo() {
                statusStorageDue = false
                cardMeta[serial]?.storage = StorageSnapshot(info: st, at: Date())
                saveMeta()
            }
        } catch {
            if !isCancellationError(error) { log("Status read failed: \(error.localizedDescription)") }
        }
    }
}
