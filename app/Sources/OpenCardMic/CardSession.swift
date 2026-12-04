import Foundation
import CoreBluetooth

/// One advertisement seen while scanning. `serial` is set only when the manufacturer data decodes to a
/// known client id AND carries a valid serial; a name alone never produces a serial.
struct ScanHit {
    let id: UUID
    let name: String
    let serial: String?
    let rssi: Int
}

/// All CoreBluetooth work stays on the main queue. The two delegate conformances are `@preconcurrency`
/// because CoreBluetooth's protocols are not annotated; the manager is created with `DispatchQueue.main`,
/// so the main-actor assumption holds (and is checked at runtime).
@MainActor
final class CardSession: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    private let logger: @MainActor (String) -> Void
    private let onState: @MainActor (CBManagerState) -> Void

    private var central: CBCentralManager?
    private let sendGate = AsyncGate()
    private var peripheral: CBPeripheral?
    private var chars: [String: CBCharacteristic] = [:]
    private(set) var disconnected = false
    /// Set when a disconnect could not be confirmed: the controller must not reuse this session.
    private(set) var retired = false
    /// True once bind and subscriptions are done and the link is up; reset by any disconnect or reset.
    private(set) var isOpen = false
    /// The last unsolicited record-state update (opcode 00) seen on this link.
    private(set) var lastRecordState: RecordStateReport?
    var onLinkLost: (@MainActor () -> Void)?
    /// Set by the controller for the one connection that follows the user's "Pair this device" tap. A key is
    /// generated only then; every other connection only uses a key that already exists.
    var allowPairing = false
    /// Button presses (0...5) reported by A8 while pairing.
    var onPairProgress: (@MainActor (CardPairingState) -> Void)?
    /// The serial of the device this session is being connected to. Set by the controller before every connect so lock
    /// reports, keys and device reads are bound to that device and never to whichever device is selected at the time.
    var targetSerial: String?
    /// Called after every unlock step with the serial it concerns and the result (see CardLock.swift for the RAM-key note).
    var onLockStatus: (@MainActor (String?, CardLockStatus) -> Void)?
    /// Every successful read of opcode 24, including the handshake's: the single ingest point for device state.
    var onDeviceInfo: (@MainActor (String?, DeviceInfo) -> Void)?
    /// One key per device: the store is chosen by `targetSerial` at unlock time.
    var keyStoreFor: (String) -> CardKeyStore = { KeychainCardKeyStore(serial: $0) }
    /// Heartbeat interval to give a supporting device after every unlock (0 = off; nil: leave the device alone).
    var heartbeatSeconds: UInt8?
    /// Capabilities remembered for this device with the firmware version they were read on.
    var cachedCaps: (firmware: String, bits: UInt8)?
    /// The B4 flag byte of the last B3 reply (6-byte reply), for the same firmware version. Not persisted: read again when needed.
    private var cachedFlagMask: (firmware: String, mask: UInt8?)?
    private var cachedCueMask: (firmware: String, mask: UInt8?)?
    /// The cue bits of the last B3 read on this link: what `send` lets B1/B2 frames use.
    private(set) var currentCueMask: UInt8 = 0
    var otaCleanupFlags = OtaCleanupFlags()
    private var otaCleanupDoneThisLink = false
    /// A heartbeat that was refused for a pending update (02) or stopped by a fault (04) is armed again at the next
    /// foreground. Once per link for a fault, so there is never a retry loop.
    private(set) var heartbeatRearmWanted = false
    private var faultRearmedThisLink = false
    /// The firmware version last known for this device (from its record), the key the capability cache belongs to.
    var knownFirmware: String?
    /// Serials whose clock was read back with B6 in this app run.
    private var clockVerified = Set<String>()
    private var clockLocalThisLink = false
    private var clockSentAt: Date?
    var onCapabilities: (@MainActor (String?, String, UInt8) -> Void)?
    /// A heartbeat frame arrived, and any characteristic update at all (each one wakes a suspended app).
    var onHeartbeat: (@MainActor (HeartbeatFrame) -> Void)?
    /// The app state for diagnostic lines ("active", "background"...), supplied by the controller.
    var appStateName: () -> String = { "?" }
    var appIsActive: () -> Bool = { false }
    /// A scan result whose advertisement names the card's body color.
    var onColorSeen: ((String, CardColor) -> Void)?
    /// The identifier of the stored (selected) device, for state restoration.
    var storedPeripheralID: () -> UUID? = { nil }
    /// The app is not active: a connect stays pending without a timeout and nothing is scanned.
    var backgroundConnect: () -> Bool = { false }
    private var restoredAdopt = false
    private var rejectedThrottle = LogThrottle(interval: 30)
    /// true: the card declined the heartbeat (`b4 00 00`); false: it accepted a non-zero interval.
    var onHeartbeatDeclined: (@MainActor (Bool) -> Void)?
    var onAnyUpdate: (@MainActor () -> Void)?
    private var handledHeartbeat = false
    /// Live audio: whether the user wants it, and whether this connection put the card into stream mode (it is RAM-only on
    /// the card and resets to local on every disconnect).
    var liveWanted = false
    /// A restart of a stuck card needs the link open after the unlock even though 24 stays silent.
    var tolerateStuck = false
    private(set) var streamModeSet = false
    var onLivePacket: (@MainActor ([UInt8]) -> Void)?
    var onRecordStateFrame: (@MainActor (RecordStateReport) -> Void)?
    /// A battery (E1) or USB-disk (21) frame: seen by the app first, then still delivered to a request waiting for it.
    var onLiveFrame: (@MainActor (CardPush) -> Void)?
    /// The haptics mask to give a supporting device after every unlock (nil: leave the device alone).
    var hapticsMask: UInt8?
    /// Set by the controller from the device's record.
    var lockKnowledge: LockKnowledge = .unknown
    var onLockKnowledge: (@MainActor (String?, LockKnowledge) -> Void)?
    var onRestore: (@MainActor () -> Void)?
    var onDeviceStoppedRecording: (@MainActor (StartRecordReply) -> Void)?
    /// A stop completion the card pushed on its own (`02 00 <status> <dur> <filename>`, e.g. after a button stop).
    var onRecordingStopCompleted: (@MainActor (StoppedRecording) -> Void)?
    var openPeripheralID: UUID? { return isOpen ? peripheral?.identifier : nil }

    private let stepWaiter = OneShotWaiter<Void>()
    private let scanWaiter = OneShotWaiter<UUID?>()
    private let disconnectWaiter = OneShotWaiter<Void>()
    private let dropWaiter = OneShotWaiter<Void>()
    private var opWaiters: [UInt8: OneShotWaiter<[UInt8]?>] = [:]
    private var terminalError: Error?
    private var seenAdvertised = Set<UUID>()

    private var scanSeen = 0
    private var scanHandler: (@MainActor (ScanHit) -> Bool)?
    private var discovered: [UUID: CBPeripheral] = [:]

    private static let queuedOps: Set<UInt8> = [CardProtocol.opBind, CardProtocol.opDeviceInfo,
                                                CardProtocol.opList, CardProtocol.opFetch,
                                                CardProtocol.opChannel, CardProtocol.opStorage,
                                                CardProtocol.opStartRecord, CardProtocol.opRecordControl,
                                                CardProtocol.opDelete, CardProtocol.opOtaPrepare,
                                                CardProtocol.opBattery, CardProtocol.opHaptics, CardCue.opVibrate, CardCue.opLed, CardProtocol.opCapability, HeartbeatProtocol.opInterval, CardProtocol.opRtcRead, CardProtocol.opRecordMode, RecordModeRecovery.opQuery, CardDiag.op, CardDiagPages.op, CardProtocol.opOtaTrigger, DeviceRestart.opRestart, CardLock.opDiagnostics,
                                                CardLock.opProvision, CardLock.opChallenge, CardLock.opAuth,
                                                CardLock.opPairStatus]
    private static let maxQueuedPerOp = 16
    private var queues: [UInt8: [[UInt8]]] = [:]
    private var requestsInFlight = RequestTracker()
    private(set) var lastRecordStateAt: Date?

    private var fileSink: ((Data) -> Void)?

    init(log: @escaping @MainActor (String) -> Void,
         onState: @escaping @MainActor (CBManagerState) -> Void) {
        self.logger = log
        self.onState = onState
        super.init()
    }

    var hasManager: Bool { return central != nil }
    var managerState: CBManagerState? { return central?.state }

    /// Creates the CBCentralManager (this is what triggers the Bluetooth permission prompt).
    func startManager() {
        if central == nil {
            let options: [String: Any] = [CBCentralManagerOptionRestoreIdentifierKey: "com.wizzyto12.opencardmic.central"]
            central = CBCentralManager(delegate: self, queue: DispatchQueue.main, options: options)
        }
    }

    /// Clears everything that belongs to a previous operation (the manager is kept). Any wait still
    /// pending is resolved (cancelled), never abandoned.
    /// With `keepLink` an open connection is kept and reused; otherwise everything about the link is cleared.
    func resetForNewOperation(keepLink: Bool = false) {
        terminalError = nil
        cancelPendingWaits()
        queues = [:]
        fileSink = nil
        if keepLink && isOpen { return }
        chars = [:]
        peripheral = nil
        disconnected = false
        isOpen = false
        lastRecordState = nil
        streamModeSet = false
    }

    /// Chooses a peripheral by the identifier saved at pairing, without scanning (also after state restoration).
    func selectKnown(_ id: UUID) throws {
        var found = discovered[id]
        if found == nil, let c = central {
            found = c.retrievePeripherals(withIdentifiers: [id]).first
            if found == nil {
                found = c.retrieveConnectedPeripherals(withServices: [CBUUID(string: CardProtocol.serviceUUID)])
                    .first { $0.identifier == id }
                if found != nil { log("Device found among the connected peripherals") }
            }
        }
        guard let p = found else {
            throw SyncFailure("The device isn't known to Bluetooth yet")
        }
        discovered[id] = p
        peripheral = p
        p.delegate = self
    }

    func clearRecordStateUpdate() {
        lastRecordState = nil
    }

    /// Returns when the open link drops (or the task is cancelled).
    func waitForLinkDrop(timeout: Double = 86_400) async {
        guard isOpen else { return }
        _ = try? await dropWaiter.wait(tag: "drop", timeout: timeout, onTimeout: { .success(()) }, start: {})
    }

    /// Resolves every pending wait of the current operation (Stop, teardown).
    func cancelPendingWaits() {
        stepWaiter.resolveAny(.failure(CancellationError()))
        failAllWaiters()
        finishScan(nil)
    }

    /// Stops a running scan; `scan` then returns nil.
    func cancelScan() {
        finishScan(nil)
    }

    /// Chooses the peripheral (seen in the last scan) that `connectAndOpen` will use.
    func select(_ id: UUID) throws {
        guard let p = discovered[id] else {
            throw SyncFailure("The device is no longer in range")
        }
        peripheral = p
        p.delegate = self
    }

    private func log(_ s: String) {
        logger(s)
    }

    private func pause(_ seconds: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    // MARK: single pending step (power-on, connect, discovery, subscribe, write)

    private func step(_ tag: String, _ what: String, timeout: Double, _ start: () -> Void) async throws {
        if let e = terminalError { throw e }
        do {
            try await stepWaiter.wait(tag: tag,
                                      timeout: timeout,
                                      onTimeout: { .failure(StepTimeout(what)) },
                                      start: start)
        } catch let e as StepTimeout {
            terminalError = e
            throw e
        }
    }

    // MARK: waiting for notifications per opcode

    private func opWaiter(_ op: UInt8) -> OneShotWaiter<[UInt8]?> {
        if let w = opWaiters[op] { return w }
        let w = OneShotWaiter<[UInt8]?>()
        opWaiters[op] = w
        return w
    }

    private func deliver(_ op: UInt8, _ payload: [UInt8]) {
        if let w = opWaiters[op], w.complete(tag: String(op), .success(payload)) { return }
        guard CardSession.queuedOps.contains(op) else { return }
        var q = queues[op] ?? []
        q.append(payload)
        if q.count > CardSession.maxQueuedPerOp { q.removeFirst(q.count - CardSession.maxQueuedPerOp) }
        queues[op] = q
    }

    private func drain(_ op: UInt8) {
        queues[op] = nil
    }

    /// nil on timeout or a dropped link; throws `CancellationError` when the task is cancelled.
    private func wait(_ op: UInt8, timeout: Double) async throws -> [UInt8]? {
        try Task.checkCancellation()
        if var q = queues[op], !q.isEmpty {
            let first = q.removeFirst()
            queues[op] = q
            return first
        }
        if disconnected { return nil }
        let w = opWaiter(op)
        w.resolveAny(.success(nil))
        return try await w.wait(tag: String(op), timeout: timeout, onTimeout: { .success(nil) }, start: {})
    }

    private func failAllWaiters() {
        for (_, w) in opWaiters {
            w.resolveAny(.success(nil))
        }
    }

    // MARK: Bluetooth power

    func ensurePoweredOn() async throws {
        startManager()
        guard let c = central else {
            throw SyncFailure("Bluetooth is unavailable")
        }
        switch c.state {
        case .poweredOn:
            return
        case .unknown, .resetting:
            try await step("powerOn", "Bluetooth", timeout: 8) {}
        case .poweredOff:
            throw SyncFailure("Bluetooth is off")
        case .unauthorized:
            throw SyncFailure("Bluetooth access is off (Settings → OpenCardMic)")
        case .unsupported:
            throw SyncFailure("Bluetooth LE isn't supported")
        @unknown default:
            throw SyncFailure("Bluetooth isn't ready")
        }
    }

    // MARK: scan

    /// Scans until `onHit` returns true (the matching peripheral's id is returned), the timeout passes,
    /// or `cancelScan` is called (all return nil). Cancelling the task throws. Every discovered peripheral
    /// is retained for `select`.
    func scan(timeout: Double, onHit: @escaping @MainActor (ScanHit) -> Bool) async throws -> UUID? {
        try await ensurePoweredOn()
        finishScan(nil)
        scanHandler = onHit
        scanSeen = 0
        seenAdvertised = []
        discovered = [:]
        defer {
            scanHandler = nil
            central?.stopScan()
        }
        let found = try await scanWaiter.wait(tag: "scan",
                                              timeout: timeout,
                                              onTimeout: { .success(nil) },
                                              start: {
            self.central?.scanForPeripherals(withServices: nil,
                                             options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        })
        log("Scan finished, devices seen: \(scanSeen)")
        return found
    }

    private func finishScan(_ id: UUID?) {
        central?.stopScan()
        scanWaiter.complete(tag: "scan", .success(id))
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        scanSeen += 1
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = localName ?? peripheral.name
        let mdData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let nameText = [localName, peripheral.name].compactMap { $0 }.joined(separator: " ")
        if (nameText.contains("Note") || mdData != nil), !seenAdvertised.contains(peripheral.identifier) {
            seenAdvertised.insert(peripheral.identifier)
            let hex = mdData.map { CardProtocol.hex([UInt8]($0.prefix(40))) } ?? "—"
            log("Advert: local=\(localName ?? "—") name=\(peripheral.name ?? "—") mfr=\(hex) id \(peripheral.identifier.uuidString)")
        }
        if let md = mdData, let adv = CardProtocol.decodeManufacturer([UInt8](md)), adv.known,
           let color = CardColorParser.parse([UInt8](md)),
           let colorSerial = CardMatcher.normalizeSerial(adv.serial) {
            onColorSeen?(colorSerial, color)
        }
        guard scanWaiter.isPending, let handler = scanHandler else { return }
        var serial: String? = nil
        if let md = mdData,
           let adv = CardProtocol.decodeManufacturer([UInt8](md)),
           adv.known {
            serial = CardMatcher.normalizeSerial(adv.serial)
        }
        discovered[peripheral.identifier] = peripheral
        let rssiValue = RSSI.intValue == 127 ? -127 : RSSI.intValue
        let hit = ScanHit(id: peripheral.identifier,
                          name: name ?? "Recording device",
                          serial: serial,
                          rssi: rssiValue)
        if handler(hit) {
            log("Selected device \(hit.name) SN \(serial ?? "—") rssi \(rssiValue) id \(peripheral.identifier.uuidString)")
            finishScan(peripheral.identifier)
        }
    }

    // MARK: connect + open

    func connectAndOpen(attempts: Int = 3, connectTimeout: Double = LinkTimeouts.connect) async throws {
        guard let p = peripheral else { throw SyncFailure("No device selected") }
        var last: Error = SyncFailure("No connection to the device")
        for i in 1...attempts {
            do {
                try Task.checkCancellation()
                log("Connecting, attempt \(i)/\(attempts)")
                try await connectOnce(p, timeout: connectTimeout)
                try await openSession(p)
                isOpen = true
                faultRearmedThisLink = false
                otaCleanupDoneThisLink = false
                // After the link is open (the configurators need it) and after the unlock, still under the caller's
                // operation lease. Haptics first, then the heartbeat; neither throws.
                await postUnlockConfiguration()
                return
            } catch {
                if isCancellationError(error) || Task.isCancelled {
                    throw CancellationError()
                }
                last = error
                log("Attempt \(i) failed: \(error.localizedDescription)")
                failAllWaiters()
                guard await confirmDisconnected(p) else {
                    retired = true
                    throw SyncFailure("Timed out: disconnecting")
                }
                terminalError = nil
                if error is CardLockFailure { throw error }
                if i < attempts {
                    try await pause(1)
                }
            }
        }
        throw last
    }

    /// Cancels the link and waits (bounded, even when the calling task is already cancelled) until the
    /// disconnect callback arrives. False when it could not be confirmed.
    private func confirmDisconnected(_ p: CBPeripheral) async -> Bool {
        if p.state == .disconnected {
            disconnected = true
            return true
        }
        disconnected = false
        let ok: Bool = await Task { @MainActor [self] in
            do {
                try await disconnectWaiter.wait(tag: "disconnect",
                                                timeout: 5,
                                                onTimeout: { .failure(StepTimeout("disconnecting")) },
                                                start: { self.central?.cancelPeripheralConnection(p) })
                return true
            } catch {
                return p.state == .disconnected
            }
        }.value
        if ok { disconnected = true }
        return ok
    }

    private func connectOnce(_ p: CBPeripheral, timeout: Double) async throws {
        disconnected = false
        isOpen = false
        restoredAdopt = false
        chars = [:]
        queues = [:]
        let background = backgroundConnect()
        log(NotifyLines.pendingConnect(id: p.identifier.uuidString, background: background, appState: appStateName()))
        try await step("connect", "connecting", timeout: background ? max(timeout, BackgroundLinkPolicy.pendingConnect) : timeout) {
            self.central?.connect(p, options: nil)
        }
        log("Connected (state=\(appStateName()))")
    }

    private func openSession(_ p: CBPeripheral) async throws {
        let svcUUID = CBUUID(string: CardProtocol.serviceUUID)
        try await step("services", "discovering services", timeout: 10) {
            p.discoverServices([svcUUID])
        }
        guard let svc = p.services?.first(where: { $0.uuid == svcUUID }) else {
            throw SyncFailure("Service 6e400001 not found")
        }
        try await step("characteristics", "discovering characteristics", timeout: 10) {
            p.discoverCharacteristics(nil, for: svc)
        }
        for key in [2, 3, 6] where chars[CardProtocol.char(key)] == nil {
            throw SyncFailure("Missing characteristic 6e40000\(key)")
        }

        let plan: [(Int, Bool)] = [(2, true), (6, true), (4, false), (7, false)]
        for (n, required) in plan {
            guard let ch = chars[CardProtocol.char(n)] else {
                if required { throw SyncFailure("Missing characteristic 6e40000\(n)") }
                continue
            }
            do {
                try await step("subscribe:\(CardProtocol.char(n))", "subscribing 000\(n)", timeout: 10) {
                    p.setNotifyValue(true, for: ch)
                }
            } catch {
                if required || terminalError != nil || disconnected || isCancellationError(error) { throw error }
                log("Optional 000\(n) not subscribed: \(error.localizedDescription)")
            }
        }

        let mtu = p.maximumWriteValueLength(for: .withoutResponse) + 3
        if liveWanted && mtu < LiveAudio.minMTU { log("MTU \(mtu) is below \(LiveAudio.minMTU): live packets may not fit one notification") }
        log("MTU: write withResponse \(p.maximumWriteValueLength(for: .withResponse)), withoutResponse \(p.maximumWriteValueLength(for: .withoutResponse)) (ATT MTU ≈ withoutResponse + 3)")
        // A3 + unlock FIRST: a locked card silently drops 0B, E5 and 24, so the handshake below can only follow it.
        // Firmware v19 answers 0B 01; v14 never does and ignores everything until E5 sets its clock.
        // So bind is best-effort, E5 always follows, and the 24 reply is the liveness check.
        freshHandshakeInfo = nil
        let t0 = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }
        let handshake = ConnectHandshake(
            unlock: { [self] in try await runUnlock() },
            bind: { [self] in
                drain(CardProtocol.opBind)
                try await send(CardProtocol.encodeBind())
                if try await wait(CardProtocol.opBind, timeout: 1) != nil {
                    log("Bind acknowledged after \(ms()) ms")
                    try await pause(0.5)
                    return true
                }
                log("Bind not acknowledged (older firmware), continuing after \(ms()) ms")
                return false
            },
            setClock: { [self] in
                try await setDeviceClock()
                log("E5 sent at \(ms()) ms (local clock \(clockLocalThisLink))")
            },
            readInfo: { [self] in
                do {
                    let info = try await deviceInfo()
                    log("24 reply after \(ms()) ms, firmware \(info.version ?? "unknown")")
                    await reconcileClock(afterReading: info)
                    return info
                } catch let e as SyncFailure where e.message.hasPrefix("No response to 24") {
                    log("No 24 reply after \(ms()) ms")
                    return nil
                }
            })
        switch try await handshake.run() {
        case .ready(let info):
            freshHandshakeInfo = (info, Date())
        case .locked(let outcome):
            switch outcome {
            case .needsPairing: throw CardLockFailure(status: .needsPairing)
            case .pairRejected: throw CardLockFailure(status: .pairRejected)
            case .pairTimedOut: throw CardLockFailure(status: .pairTimedOut)
            case .unresponsive:
                if tolerateStuck { return }
                throw DeviceStuck()
            default: throw DeviceUnreachable()
            }
        case .noStatusReply:
            throw DeviceUnreachable()
        }
    }

    /// Runs before bind, the clock, every read and the firmware updater: a locked card silently drops all of
    /// those. Reports the result to the UI and returns it; the caller turns a failure into a `CardLockFailure`.
    private func runUnlock() async throws -> UnlockOutcome {
        let pairing = allowPairing
        allowPairing = false
        var unlocker = CardUnlocker(transport: self, store: keyStoreFor(targetSerial ?? "unknown"))
        unlocker.knowledge = lockKnowledge
        unlocker.onKnowledge = { [weak self] k in
            guard let me = self else { return }
            me.lockKnowledge = k
            me.onLockKnowledge?(me.targetSerial, k)
        }
        unlocker.log = { [weak self] in self?.log($0) }
        let report = onPairProgress
        let outcome = try await unlocker.unlock(pairing: pairing, progress: { state in
            Task { @MainActor in report?(state) }
        })
        switch outcome {
        case .unlocked(let path):
            log("Device unlocked (\(path))")
            onLockStatus?(targetSerial, .unlocked)
        case .needsPairing:
            log("Device is locked and needs pairing")
            onLockStatus?(targetSerial, .needsPairing)
        case .pairRejected:
            log("Device didn't accept the pairing")
            onLockStatus?(targetSerial, .pairRejected)
        case .pairTimedOut:
            log("Pairing window didn't open in time")
            onLockStatus?(targetSerial, .pairTimedOut)
        case .noResponse, .unresponsive:
            break
        }
        return outcome
    }

    /// The 24 reply read at the end of the handshake, reusable once within a few seconds so callers
    /// don't ask twice.
    private var freshHandshakeInfo: (DeviceInfo, Date)?

    /// Cleanup path used after success, error, Stop and release: no commands are sent, the link is just cut.
    /// The wait for confirmation is bounded and happens even when the caller is cancelled. An unconfirmed
    /// disconnect retires this session.
    func disconnect(reason: String? = nil) async {
        if let reason = reason { log("Disconnecting: \(reason)") }
        cancelPendingWaits()
        fileSink = nil
        isOpen = false
        dropWaiter.resolveAny(.success(()))
        guard let p = peripheral else {
            log("Disconnected from device")
            return
        }
        if p.state == .disconnected {
            disconnected = true
        } else if !(await confirmDisconnected(p)) {
            retired = true
            log("Disconnect wasn't confirmed; this session will be replaced")
        }
        log("Disconnected from device")
    }

    // MARK: sending (the only path to characteristic 0003)

    private func send(_ frame: [UInt8], scope: CommandScope = .read) async throws {
        await sendGate.acquire()
        defer { sendGate.release() }
        if let e = terminalError { throw e }
        try Task.checkCancellation()
        try CardProtocol.validate(frame, scope: scope, cueMask: currentCueMask)
        guard let p = peripheral, let ch = chars[CardProtocol.char(3)] else {
            throw SyncFailure("No connection for writing")
        }
        let wantNoResponse = frame[0] == CardProtocol.opBind || frame[0] == CardProtocol.opRtc
            || DeviceRestart.prefersWithoutResponse(frame[0])
        let canResp = ch.properties.contains(.write)
        let canNoResp = ch.properties.contains(.writeWithoutResponse)
        var order: [CBCharacteristicWriteType] = []
        if wantNoResponse {
            if canNoResp { order.append(.withoutResponse) }
            if canResp { order.append(.withResponse) }
        } else {
            if canResp { order.append(.withResponse) }
            if canNoResp { order.append(.withoutResponse) }
        }
        if order.isEmpty { throw SyncFailure("Characteristic 0003 doesn't support writes") }
        log("-> \(frame[0] == CardLock.opProvision ? "a5 <key hidden>" : CardProtocol.hex(frame))")
        for (i, writeType) in order.enumerated() {
            do {
                let limit = p.maximumWriteValueLength(for: writeType)
                if frame.count > p.maximumWriteValueLength(for: .withoutResponse) {
                    log("Warning: frame \(frame.count) B > no-response limit \(p.maximumWriteValueLength(for: .withoutResponse)) B")
                }
                if frame.count > limit {
                    throw SyncFailure("The frame (\(frame.count) bytes) exceeds the write limit (\(limit))")
                }
                if writeType == .withResponse {
                    try await step("write:\(CardProtocol.char(3))", "write", timeout: 10) {
                        p.writeValue(Data(frame), for: ch, type: .withResponse)
                    }
                } else {
                    let deadline = Date().addingTimeInterval(3)
                    while !p.canSendWriteWithoutResponse {
                        if disconnected || p.state != .connected {
                            throw SyncFailure("The device disconnected")
                        }
                        if Date() > deadline {
                            throw SyncFailure("Timed out: write queue is full")
                        }
                        try await pause(0.01)
                    }
                    p.writeValue(Data(frame), for: ch, type: .withoutResponse)
                    try await pause(0.05)
                }
                return
            } catch {
                if isCancellationError(error) || terminalError != nil || disconnected { throw error }
                if i == order.count - 1 { throw error }
                log("Write failed (\(error.localizedDescription)), trying the other type")
            }
        }
    }

    // MARK: high-level operations

    func deviceInfo() async throws -> DeviceInfo {
        if let (info, at) = freshHandshakeInfo {
            freshHandshakeInfo = nil
            if Date().timeIntervalSince(at) < 3 { return info }
        }
        // A read, safe to repeat: a lost reply is asked for again within the same total wait.
        let waits = ReplyRetry.slices(total: LinkTimeouts.command)
        let got = try await ReplyRetry.firstReply(waits: waits) { [self] w in
            drain(CardProtocol.opDeviceInfo)
            try await send(CardProtocol.encodeSimple(CardProtocol.opDeviceInfo))
            return try await wait(CardProtocol.opDeviceInfo, timeout: w)
        }
        guard let payload = got.reply else {
            throw SyncFailure("No response to 24 (device info)")
        }
        guard let info = CardProtocol.parseDeviceInfo(payload) else {
            throw SyncFailure("Response to 24 too short: \(CardProtocol.hex(payload))")
        }
        onDeviceInfo?(targetSerial, info)
        return info
    }

    /// B0 and B4 (and the B3 capability query behind them) for the device that was just unlocked.
    func postUnlockConfiguration() async {
        let info = freshHandshakeInfo?.0
        let version = info?.version
        let sequence = PostUnlockSequence(steps: [
            { [self] in await runOtaCleanupIfNeeded() },
            { [self] in await applyHaptics(version: version.flatMap { FirmwareVersion($0) }) },
            { [self] in await recoverRecordMode() },
            { [self] in await applyRecordMode(recording: false) },
            { [self] in await applyHeartbeat(firmware: version) },
            { [self] in await verifyClock() },
            { [self] in await playQueuedCue() }
        ])
        await sequence.run(isOpen: isOpen)
    }

    /// 0E after every connect and unlock: a card left in stream mode (10) writes no files, so it is put back to local.
    /// Lock-capable cards only (our firmware); a failure is logged and ignored.
    func recoverRecordMode() async {
        guard isOpen, lockKnowledge == .lockCapable else { return }
        guard let mode = await queryRecordMode() else { return }
        streamModeSet = (mode == LiveAudio.modeStream)
        if RecordModeRecovery.needsReset(mode: mode) {
            log("Card is in record mode 0x\(String(format: "%02X", Int(mode))): setting local mode (0D 01)")
            _ = await setRecordMode(stream: false)
        }
    }

    /// `0E`: the record mode, nil when the card doesn't answer.
    func queryRecordMode() async -> UInt8? {
        do {
            let got = try await ReplyRetry.firstReply(waits: [1.5, 1.5]) { [self] w in
                drain(RecordModeRecovery.opQuery)
                try await send([RecordModeRecovery.opQuery])
                return try await wait(RecordModeRecovery.opQuery, timeout: w)
            }
            let mode = RecordModeRecovery.parse(reply: got.reply)
            if let m = mode { log("Record mode 0x\(String(format: "%02X", Int(m)))") }
            return mode
        } catch {
            if !isCancellationError(error) { log("Record mode check failed: \(error.localizedDescription)") }
            return nil
        }
    }

    /// Sends 0D once and checks the result with 0E: the 0D reply is not relied on (a `0D 01` once got none while the card
    /// was healthy). True when the card reports the mode that was asked for.
    private func setRecordMode(stream: Bool) async -> Bool {
        let want = stream ? LiveAudio.modeStream : LiveAudio.modeLocal
        var replyOK = false
        do {
            drain(CardProtocol.opRecordMode)
            try await send(RecordModeFrame.frame(stream: stream))
            replyOK = RecordModeFrame.confirmed(reply: try await wait(CardProtocol.opRecordMode, timeout: 2.5), stream: stream)
        } catch {
            if isCancellationError(error) { return false }
            log("Record mode write failed: \(error.localizedDescription)")
        }
        let verified = await queryRecordMode()
        let ok = verified.map { $0 == want } ?? replyOK
        streamModeSet = ok ? stream : (verified == LiveAudio.modeStream)
        log("Record mode \(stream ? "11 (realtime)" : "01 (local)"): \(ok ? "confirmed" : "not confirmed")")
        return ok
    }

    /// One short look at the record state (a single 24, 1.5 s); nil when the card doesn't answer.
    func quickRecordState() async -> RecordState? {
        do {
            drain(CardProtocol.opDeviceInfo)
            try await send(CardProtocol.encodeSimple(CardProtocol.opDeviceInfo))
            if let payload = try await wait(CardProtocol.opDeviceInfo, timeout: 1.5), let info = CardProtocol.parseDeviceInfo(payload) {
                return RecordState(code: info.recState)
            }
        } catch {}
        return lastRecordState?.state
    }

    /// Restarts an unlocked card with `AF 52 42`. A running recording is stopped first (02 00, up to 3 s); the command is
    /// sent without response when the characteristic allows it, and `af 01` or a link drop within 2 s is success.
    func restartDevice() async -> DeviceRestarter.Result {
        await runOtaCleanupIfNeeded()
        let restarter = DeviceRestarter(
            recordState: { [self] in await quickRecordState() },
            stopRecording: { [self] in _ = try? await stopRecording() },
            sendRestart: { [self] in
                drain(DeviceRestart.opRestart)
                do {
                    try await send(DeviceRestart.frame, scope: .firmware)
                } catch {
                    // The card resets before it answers the write: a dropped link is the expected outcome.
                    if disconnected { return .linkDropped }
                    if isCancellationError(error) { return .nothing }
                    log("Restart write failed: \(error.localizedDescription)")
                    return .nothing
                }
                if disconnected { return .linkDropped }
                if let r = try? await wait(DeviceRestart.opRestart, timeout: DeviceRestart.successWindow) { return .reply(r) }
                return disconnected ? .linkDropped : .nothing
            })
        let result = await restarter.run()
        switch result {
        case .restarted: log("Restart: the device is restarting")
        case .updateOpen: log("Restart refused: a firmware update is still open on the device")
        case .notConfirmed: log("Restart: not confirmed")
        }
        return result
    }

    /// 0D after the unlock: realtime mode (11) when the user wants live audio, local (01) when the card reports 11 and the
    /// user does not. Stock cards take 0D as well. Only while idle: with a recording running the change is deferred
    /// (`recording: true`) and the caller retries when it ends.
    @discardableResult
    func applyRecordMode(recording: Bool) async -> RecordModeFrame.Action {
        guard LiveAudio.available else { return .none }
        let action = RecordModeFrame.action(enabled: liveWanted, streamModeSet: streamModeSet, recording: recording)
        guard isOpen, action == .setStream || action == .setLocal else { return action }
        _ = await setRecordMode(stream: action == .setStream)
        return action
    }

    /// Gives the device the haptics mask. Only lock-capable devices on s7a or newer (or one that answers B3 with the
    /// haptics bit) get it; a stock device is never sent B0 or B3. Failures are logged and ignored.
    func applyHaptics(version: FirmwareVersion?) async {
        guard let mask = hapticsMask, isOpen else { return }
        switch Haptics.decide(knowledge: lockKnowledge, version: version) {
        case .no:
            return
        case .askCapability:
            do {
                let reply = try await ReplyRetry.firstReply(waits: [1.2, 1.2]) { [self] w in
                    drain(CardProtocol.opCapability)
                    try await send([CardProtocol.opCapability])
                    return try await wait(CardProtocol.opCapability, timeout: w)
                }.reply
                guard Haptics.supportsHaptics(capabilityReply: reply) else {
                    log("Haptics: the device doesn't report the capability")
                    return
                }
            } catch {
                if isCancellationError(error) { return }
                log("Haptics: capability query failed: \(error.localizedDescription)")
                return
            }
        case .send:
            break
        }
        do {
            // Silence is a lost reply: once more. An explicit `status 00` is not repeated.
            let got = try await ReplyRetry.firstReply(waits: [2.5, 2.5]) { [self] w in
                drain(CardProtocol.opHaptics)
                try await send([CardProtocol.opHaptics, mask])
                return try await wait(CardProtocol.opHaptics, timeout: w)
            }
            log("Haptics mask \(mask): \(Haptics.accepted(reply: got.reply, mask: mask) ? "accepted" : "not confirmed")")
        } catch {
            if !isCancellationError(error) { log("Haptics: B0 failed: \(error.localizedDescription)") }
        }
    }

    /// The B3 bits remembered for this link's device (nil when never read), for UI that needs no new exchange.
    var knownCaps: DeviceCaps? {
        guard let c = cachedCaps else { return nil }
        let cue = cachedCueMask.flatMap { $0.firmware == c.firmware ? $0.mask : nil }
        return DeviceCaps(version: 0, bits: c.bits, maxVib: 0, maxLedDur: 0, cueMask: cue)
    }

    /// The recording name of the last record-state frame, only when it arrived after `date` (an older one is another recording's).
    func recordFilename(since date: Date) -> String? {
        guard let at = lastRecordStateAt, at >= date, lastRecordState?.state == .recording else { return nil }
        return lastRecordState?.filename
    }

    var isRecordingKnown: Bool { return lastRecordState?.state == .recording }

    /// A cue to play once the link is open and unlocked (a verdict that arrives during the handshake).
    private var queuedCue: (cue: CardCue, at: Date)?

    func queueCue(_ cue: CardCue) {
        queuedCue = (cue, Date())
    }

    /// Plays the cue queued during the handshake, if it is still fresh.
    func playQueuedCue() async {
        guard let q = queuedCue else { return }
        queuedCue = nil
        guard Date().timeIntervalSince(q.at) < CardCuePolicy.queuedLifetime else { return }
        await playCue(q.cue)
    }

    /// B3 with the cue byte. Caps restored from the stored record carry none: one B3 read learns it (an older, shorter
    /// reply means none). Also tells `send` which B1/B2 forms the card accepts.
    func cueCaps() async -> DeviceCaps? {
        let firmware = knownFirmware ?? freshHandshakeInfo?.0.version
        var caps = await capabilities(firmware: firmware)
        if let c = caps, c.cueMask == nil, c.bits != 0 { caps = await queryCapabilities(firmware: firmware) ?? c }
        currentCueMask = caps?.cues ?? 0
        return caps
    }

    /// Fire-and-forget cue: the frames the policy allows, each with a short reply wait. The reply is logged and ignored;
    /// no failure is thrown. `recording` overrides the last known record state (a stop that was just confirmed).
    func playCue(_ cue: CardCue, recording: Bool? = nil) async {
        guard isOpen, lockKnowledge == .lockCapable else { return }
        let caps = await cueCaps()
        let frames = CardCuePolicy.frames(cue, knowledge: lockKnowledge, linkOpen: isOpen, caps: caps,
                                          recording: recording ?? isRecordingKnown)
        for frame in frames {
            do {
                let reply = try await ReplyRetry.firstReply(waits: [CardCuePolicy.replyTimeout]) { [self] w in
                    drain(frame[0])
                    try await send(frame)
                    return try await wait(frame[0], timeout: w)
                }.reply
                log("Cue \(cue.name) \(CardProtocol.hex(frame)): \(CardCueReply.parse(op: frame[0], payload: reply).text)")
            } catch {
                if isCancellationError(error) { return }
                log("Cue \(cue.name) failed: \(error.localizedDescription)")
                return
            }
        }
    }

    /// E5 on every connect after the unlock: B3 first (lock-capable devices only), then E5 in the convention the firmware
    /// reports (bit4 = it stores local time, no -8 h shift).
    private func setDeviceClock() async throws {
        let setter = ClockSetter(
            knowledge: lockKnowledge,
            cachedBits: cachedCaps?.bits,
            queryCaps: { [self] in await queryCapabilities(firmware: knownFirmware) },
            sendClock: { [self] local in
                try await send(CardProtocol.encodeRtc(CardProtocol.deviceRtcEpoch(now: Date(), timeZone: .current, localClock: local)))
                clockLocalThisLink = local
                clockSentAt = Date()
            })
        try await setter.run()
    }

    /// The 24 read shows another firmware than the capabilities were read on (an update finished): read B3 again and
    /// resend E5 if the clock convention changed.
    private func reconcileClock(afterReading info: DeviceInfo) async {
        guard lockKnowledge == .lockCapable, let version = info.version, version != cachedCaps?.firmware else { return }
        guard let caps = await queryCapabilities(firmware: version) else { return }
        guard ClockSetter.needsResend(usedLocal: clockLocalThisLink, nowLocal: caps.localClock) else { return }
        log("Clock convention changed with firmware \(version): sending E5 again")
        try? await send(CardProtocol.encodeRtc(CardProtocol.deviceRtcEpoch(now: Date(), timeZone: .current, localClock: caps.localClock)))
        clockLocalThisLink = caps.localClock
        clockSentAt = Date()
    }

    /// Diagnostic, once per serial and app run: about 1.2 s after E5 on a local-clock firmware read B6 and compare. A
    /// device more than 5 s off gets E5 once more. Logs only.
    func verifyClock() async {
        guard isOpen, clockLocalThisLink, let serial = targetSerial, !clockVerified.contains(serial) else { return }
        clockVerified.insert(serial)
        if let at = clockSentAt {
            let wait = ClockCheck.waitAfterClock - Date().timeIntervalSince(at)
            if wait > 0 { try? await pause(wait) }
        }
        do {
            let reply = try await ReplyRetry.firstReply(waits: [2, 2]) { [self] w in
                drain(CardProtocol.opRtcRead)
                try await send([CardProtocol.opRtcRead])
                return try await wait(CardProtocol.opRtcRead, timeout: w)
            }.reply
            guard let epoch = CardProtocol.parseRtc(reply) else {
                log("Clock check: no B6 reply")
                return
            }
            let skew = ClockCheck.skew(deviceEpoch: epoch, now: Date(), timeZone: .current)
            log("Clock check: device RTC is \(skew >= 0 ? "+" : "")\(skew) s from the phone's local time")
            if ClockCheck.isOff(skew: skew) {
                log("Clock check: more than \(ClockCheck.toleranceSeconds) s off, sending E5 once more")
                try await send(CardProtocol.encodeRtc(CardProtocol.deviceRtcEpoch(now: Date(), timeZone: .current, localClock: true)))
            }
        } catch {
            if !isCancellationError(error) { log("Clock check failed: \(error.localizedDescription)") }
        }
    }

    /// B3 read (always asks the device) and remembered for the firmware version it belongs to.
    private func queryCapabilities(firmware: String?) async -> DeviceCaps? {
        do {
            let reply = try await ReplyRetry.firstReply(waits: [1.2, 1.2]) { [self] w in
                drain(CardProtocol.opCapability)
                try await send([CardProtocol.opCapability])
                return try await wait(CardProtocol.opCapability, timeout: w)
            }.reply
            var caps = DeviceCaps.parse(reply)
            if let f = firmware { cachedCaps = (f, caps?.bits ?? 0); onCapabilities?(targetSerial, f, caps?.bits ?? 0) }
            else { cachedCaps = ("", caps?.bits ?? 0) }
            cachedFlagMask = (firmware ?? "", caps?.flagMask)
            if caps != nil, caps?.cueMask == nil { caps?.cueMask = 0 }
            cachedCueMask = (firmware ?? "", caps?.cueMask)
            return caps
        } catch {
            if !isCancellationError(error) { log("Capability query failed: \(error.localizedDescription)") }
            return nil
        }
    }

    /// B3, once per firmware version per device (silent firmware costs one short wait, then it is remembered).
    private func capabilities(firmware: String?) async -> DeviceCaps? {
        if let c = cachedCaps, let f = firmware, c.firmware == f {
            let mask = cachedFlagMask.flatMap { $0.firmware == f ? $0.mask : nil }
            let cue = cachedCueMask.flatMap { $0.firmware == f ? $0.mask : nil }
            return DeviceCaps(version: 0, bits: c.bits, maxVib: 0, maxLedDur: 0, flagMask: mask, cueMask: cue)
        }
        return await queryCapabilities(firmware: firmware)
    }

    /// Capabilities for B4: a card that advertises B4 flags (bit 6) but whose flag byte isn't known yet (caps restored from
    /// the stored record) is asked once, because T1 support is that byte's 0x04 bit.
    private func heartbeatCapabilities(firmware: String?) async -> DeviceCaps? {
        let caps = await capabilities(firmware: firmware)
        if let c = caps, c.heartbeatFlags, c.flagMask == nil { return await queryCapabilities(firmware: firmware) ?? c }
        return caps
    }

    /// Gives a lock-capable device that reports the heartbeat capability its B4 interval (0 switches it off). Never
    /// sent to a stock device; failures are logged and ignored.
    func applyHeartbeat(firmware: String?) async {
        guard let wanted = heartbeatSeconds, isOpen, lockKnowledge == .lockCapable else { return }
        let caps = await heartbeatCapabilities(firmware: firmware)
        heartbeatRearmWanted = false
        let configurator = HeartbeatConfigurator(exchange: { [self] frame, replyOp in
            drain(replyOp)
            try await send(frame)
            return try await wait(replyOp, timeout: 3)
        })
        let version = firmware.flatMap { FirmwareVersion($0) }
        let t1 = HeartbeatPolicy.usesT1(caps: caps, version: version, wanted: wanted)
        let outcome = await B4CleanupRetry(
            gate: lockKnowledge == .lockCapable && caps?.otaGate == true,
            cleanupAlreadyDone: otaCleanupDoneThisLink,
            apply: { [self] in await configurator.apply(knowledge: lockKnowledge, caps: caps, version: version, wanted: wanted) },
            cleanup: { [self] in
                log("Heartbeat: B4 was refused (status 02) on a card with the OTA gate: cleaning up an open transfer, then asking again")
                await sendOtaCleanup()
            }).run()
        switch outcome {
        case .skipped: break
        case .confirmed(let s):
            log("Heartbeat: device set to \(s == 0 ? "off" : "every \(s) s")\(s != 0 && t1 ? " (T1 hrtimer)" : "")")
            if s != 0 {
                onHeartbeatDeclined?(false)
                await readHeartbeatDiagnostics(reason: "after B4")
            }
        case .unavailable:
            log("Heartbeat: the device can't arm it now (b4 00 00); calls won't be detected until it reconnects")
            onHeartbeatDeclined?(true)
        case .otaPending:
            log("Heartbeat: the device has a firmware update pending (b4 status 02); trying again at the next foreground")
            heartbeatRearmWanted = true
        case .stoppedByFault:
            log("Heartbeat: the device reports it stopped the heartbeat after a fault (b4 00 04)")
            heartbeatRearmWanted = !faultRearmedThisLink
            faultRearmedThisLink = true
            await readHeartbeatPages(reason: "heartbeat fault")
        case .notConfirmed: log("Heartbeat: B4 \(wanted) was not confirmed")
        }
    }

    /// The foreground step for a heartbeat that was refused (02) or found stopped by the card: B4 is sent again, once per
    /// link for a fault and once per foreground for a pending update.
    func rearmHeartbeatIfNeeded(firmware: String?) async {
        guard heartbeatRearmWanted, isOpen, lockKnowledge == .lockCapable else { return }
        heartbeatRearmWanted = false
        log("Heartbeat: arming again")
        await applyHeartbeat(firmware: firmware)
    }

    /// A B4 query (1 byte), asked only while the app wants a heartbeat. `b4 00 04` means the card stopped it after a fault:
    /// logged, B8 read for the reason, and one re-arm per link.
    @discardableResult
    func checkHeartbeatFault(firmware: String?) async -> Bool {
        guard let wanted = heartbeatSeconds, wanted != 0, isOpen, lockKnowledge == .lockCapable,
              HeartbeatPolicy.supported(knowledge: lockKnowledge, capabilityBits: (await capabilities(firmware: firmware))?.bits,
                                        version: firmware.flatMap { FirmwareVersion($0) }) else { return false }
        do {
            drain(HeartbeatProtocol.opInterval)
            try await send(HeartbeatProtocol.encodeQuery())
            let payload = try await wait(HeartbeatProtocol.opInterval, timeout: 3)
            guard let reply = HeartbeatProtocol.Reply.parse(payload), reply.faulted else { return false }
            log("Heartbeat: the card reports it stopped the heartbeat after a fault (b4 00 04)")
            await readHeartbeatPages(reason: "heartbeat fault")
            if !faultRearmedThisLink {
                faultRearmedThisLink = true
                heartbeatRearmWanted = true
                await rearmHeartbeatIfNeeded(firmware: firmware)
            }
            return true
        } catch {
            if !isCancellationError(error) { log("B4 query failed: \(error.localizedDescription)") }
            return false
        }
    }

    /// B8 pages 0 to 2, each logged on one line. Only a lock-capable card whose B3 reply has bit 7 is asked.
    func readHeartbeatPages(reason: String) async {
        guard isOpen, lockKnowledge == .lockCapable else { return }
        let caps = await capabilities(firmware: knownFirmware)
        guard CardDiagPages.mayRead(knowledge: lockKnowledge, caps: caps) else { return }
        let pages = Array(CardDiagPages.pages) + (caps?.otaGate == true ? [CardDiagPages.otaPage] : [])
        for page in pages {
            do {
                drain(CardDiagPages.op)
                try await send(CardDiagPages.encode(page: page))
                let payload = try await wait(CardDiagPages.op, timeout: 3)
                if page == CardDiagPages.otaPage, let ota = CardDiagPages.parseOta(payload) {
                    log(CardDiagPages.otaLine(ota, reason: reason))
                } else if let parsed = CardDiagPages.parse(payload) {
                    log(CardDiagPages.line(parsed, reason: reason))
                } else {
                    log("B8 p\(page) (\(reason)): no usable reply")
                }
            } catch {
                if !isCancellationError(error) { log("B8 p\(page) (\(reason)) failed: \(error.localizedDescription)") }
                return
            }
        }
    }

    /// B7, logged decoded in one line. Only a lock-capable card whose B3 reply has bit 5 is asked; never a stock or older
    /// firmware. Silence and failures are logged and ignored.
    func readHeartbeatDiagnostics(reason: String) async {
        guard isOpen, lockKnowledge == .lockCapable else { return }
        let caps = await capabilities(firmware: knownFirmware)
        guard CardDiag.mayRead(knowledge: lockKnowledge, caps: caps) else { return }
        do {
            drain(CardDiag.op)
            try await send([CardDiag.op])
            if let payload = try await wait(CardDiag.op, timeout: 3), let report = CardDiag.parse(payload) {
                log(CardDiag.line(report, reason: reason))
            } else {
                log("B7 (\(reason)): no usable reply")
            }
        } catch {
            if !isCancellationError(error) { log("B7 (\(reason)) failed: \(error.localizedDescription)") }
        }
    }

    /// Send-then-wait with the transaction registered first: a reply that arrives while the write is still being
    /// acknowledged is delivered to this request (queued for the wait), never treated as an unsolicited frame.
    func request(_ frame: [UInt8], reply: UInt8, scope: CommandScope, timeout: Double) async throws -> [UInt8]? {
        drain(reply)
        requestsInFlight.begin(reply)
        defer { requestsInFlight.end(reply) }
        try await send(frame, scope: scope)
        return try await wait(reply, timeout: timeout)
    }

    /// Opcode 01 (start recording). Only the call recorder and the Diagnostics button use this.
    func startRecording() async throws -> StartRecordReply? {
        let frame = CardProtocol.encodeStartRecord()
        guard let payload = try await request(frame, reply: CardProtocol.opStartRecord, scope: .recording,
                                              timeout: LinkTimeouts.command) else {
            log("No response to 01 (start recording)")
            return nil
        }
        log("Start recording reply: \(CardProtocol.hex(Array(payload.prefix(40))))")
        return CardProtocol.parseStartReply(payload)
    }

    /// Opcode `02 00` (stop recording). Only the call recorder and the Diagnostics button use this. The firmware
    /// sends no reply on success and `02 <cmd> 00` on refusal, so the outcome is decided by `RecordStopJudge`
    /// from the reply (if any) and a fresh record-state read.
    func stopRecording() async throws -> StopJudgement {
        var reply: StopRecordReply? = nil
        if let payload = try await request(CardProtocol.encodeStopRecord(), reply: CardProtocol.opRecordControl,
                                           scope: .recording, timeout: 2) {
            log("Stop recording reply: \(CardProtocol.hex(Array(payload.prefix(40))))")
            reply = CardProtocol.parseStopReply(payload)
        } else {
            log("No reply to 02 (normal on success); confirming with the record state")
        }
        if reply?.ok == true { return .stopped }
        try await Task.sleep(nanoseconds: 500_000_000)
        let state = try? await readRecordState()
        let verdict = RecordStopJudge.judge(reply: reply, stateAfter: state)
        log("Stop recording: \(verdict)")
        return verdict
    }

    /// Fresh record state: the 24 device info reply (and the unsolicited 00 update when one arrives).
    func readRecordState() async throws -> RecordState {
        let info = try await deviceInfo()
        return RecordState(code: info.recState)
    }

    /// Opcode 05 for one strictly-named recording. Only the delete-after-backup path calls this.
    func deleteFile(name: String) async throws -> Bool {
        let frame = try CardProtocol.encodeDelete(name: name)
        drain(CardProtocol.opDelete)
        try await send(frame, scope: .cleanup)
        guard let payload = try await wait(CardProtocol.opDelete, timeout: LinkTimeouts.command) else {
            log("No response to 05 for \(name)")
            return false
        }
        log("Delete reply: \(CardProtocol.hex(payload))")
        return CardProtocol.parseDeleteReply(payload)
    }

    /// Read-only E8 query. nil when the device doesn't answer or the reply can't be parsed.
    func storageInfo() async throws -> StorageInfo? {
        drain(CardProtocol.opStorage)
        try await send(CardProtocol.encodeSimple(CardProtocol.opStorage))
        guard let payload = try await wait(CardProtocol.opStorage, timeout: LinkTimeouts.command) else {
            log("No response to E8 (storage)")
            return nil
        }
        let info = CardProtocol.parseStorage(payload)
        if info == nil { log("Unparsable E8 reply: \(CardProtocol.hex(Array(payload.prefix(40))))") }
        return info
    }

    func listFiles() async throws -> [FileEntry] {
        drain(CardProtocol.opList)
        try await send(CardProtocol.encodeList())
        guard var payload = try await wait(CardProtocol.opList, timeout: LinkTimeouts.command) else {
            throw SyncFailure("No response to 03 (file list)")
        }
        var entries: [FileEntry] = []
        while true {
            let page = CardProtocol.parseFileListPage(payload)
            log("List 03: \(payload.count) bytes, entries \(page.count), truncated \(page.truncated)")
            guard !page.truncated else {
                throw SyncFailure("Truncated list 03 (\(payload.count) bytes); probably BLE MTU")
            }
            entries.append(contentsOf: page.entries)
            if page.count < CardProtocol.pageSize {
                break
            }
            guard let next = try await wait(CardProtocol.opList, timeout: 0.8) else { break }
            payload = next
        }
        return entries
    }

    func selectBleChannel() async throws {
        drain(CardProtocol.opChannel)
        try await send(CardProtocol.encodeChannelBle())
        if try await wait(CardProtocol.opChannel, timeout: 2) == nil {
            log("No response to 0A 00 (continuing)")
        }
    }

    private final class ProgressGate {
        var last = Date.distantPast
    }

    /// Downloads one file into the caller-provided `<name>.part` through the off-main writer and returns the byte
    /// count once the file is complete and size-checked. The caller commits it (so it can refuse to replace an
    /// upload source in flight). On any failure or cancellation only that incomplete `.part` is removed.
    /// `progress` runs at most four times a second, plus one final call.
    func fetch(name: String,
               expectedSize: Int?,
               part: URL,
               progress: @escaping @MainActor (Int) -> Void) async throws -> Int {
        guard RecordingFilename.isValid(name), part.lastPathComponent == name + ".part" else {
            throw SyncFailure("The device sent an invalid file name")
        }
        if let e = expectedSize, !SizeBounds.isValid(e) {
            throw SyncFailure("The device reported an impossible size (\(e) bytes)")
        }
        if disconnected { throw SyncFailure("The device disconnected") }
        let fm = FileManager.default
        let writer = try TransferWriter(url: part, maxBytes: expectedSize ?? SizeBounds.maxRecordingBytes)
        let gate = ProgressGate()
        let startedAt = Date()
        fileSink = { data in
            writer.append(data)
            let now = Date()
            if now.timeIntervalSince(gate.last) >= 0.25 {
                gate.last = now
                progress(writer.receivedBytes)
            }
        }

        do {
            drain(CardProtocol.opFetch)
            try await send(try CardProtocol.encodeFetch(name))
            guard let first = try await wait(CardProtocol.opFetch, timeout: LinkTimeouts.command), let firstStatus = first.first else {
                throw SyncFailure("No response to 04")
            }
            if firstStatus == 0 {
                throw SyncFailure("The device refused the file (04 00)")
            }
            var done = firstStatus == 2
            while !done {
                if let r = try await wait(CardProtocol.opFetch, timeout: 0.5) {
                    let status = r.first ?? 0
                    if status == 0 {
                        throw SyncFailure("The device reported an error (04 00) after \(writer.receivedBytes) bytes")
                    }
                    if status == 2 { done = true }
                } else {
                    if disconnected {
                        throw SyncFailure("Connection lost after \(writer.receivedBytes) bytes")
                    }
                    if Date().timeIntervalSince(writer.lastAppend) > 5 {
                        throw SyncFailure("Transfer stalled: no data for 5 s after \(writer.receivedBytes) bytes")
                    }
                }
                if let f = writer.currentFailure { throw f }
            }
            try await pause(0.3)
            fileSink = nil
            let received = try await writer.finish()
            try Task.checkCancellation()
            let elapsed = max(0.001, Date().timeIntervalSince(startedAt))
            let kbps = Double(received) / 1024.0 / elapsed
            log("Fetch done: received \(received) B, expected \(expectedSize.map { String($0) } ?? "?"), \(String(format: "%.1f", elapsed)) s, \(String(format: "%.1f", kbps)) KB/s")
            if let expected = expectedSize, received != expected {
                throw SyncFailure("Wrong size: received \(received), expected \(expected)")
            }
            if received <= 0 { throw SyncFailure("The device sent an empty file") }
            try Task.checkCancellation()
            progress(received)
            return received
        } catch {
            fileSink = nil
            await writer.abort()
            try? fm.removeItem(at: part)
            throw error
        }
    }

    // MARK: firmware update (the only code that sends F6/E6 or writes the OTA data characteristic; used by FirmwareInstaller)

    enum OtaPrepareResult: Equatable {
        case ready
        case notReady(UInt8)
        case noReply
    }

    /// Firmware-scope request/reply for the pre-install switch-offs (E4 / F3).
    /// Every frame sent through here is idempotent (queries and switch-offs), so a lost reply is asked for again.
    func firmwareExchange(_ frame: [UInt8], reply: UInt8, timeout: Double = 3) async throws -> [UInt8]? {
        return try await ReplyRetry.firstReply(waits: Array(repeating: timeout, count: ReplyRetry.attempts)) { [self] w in
            drain(reply)
            try await send(frame, scope: .firmware)
            return try await wait(reply, timeout: w)
        }.reply
    }

    /// `F6 <sel> <md5>`. The device deletes any staged file and answers `F6 01` when it can take the package.
    func otaPrepare(target: OtaTarget, md5: [UInt8]) async throws -> OtaPrepareResult {
        let frame = try CardProtocol.encodeOtaPrepare(target: target, md5: md5)
        // F6 01 deletes any staged file first, so asking again when the reply was lost is safe (no data has been sent yet).
        let got = try await ReplyRetry.firstReply(waits: ReplyRetry.slices(total: LinkTimeouts.command)) { [self] w in
            drain(CardProtocol.opOtaPrepare)
            try await send(frame, scope: .firmware)
            return try await wait(CardProtocol.opOtaPrepare, timeout: w)
        }
        guard let payload = got.reply else { return .noReply }
        switch FirmwareReply.parse(payload) {
        case .ready:
            let caps = await cueCaps()
            if let serial = targetSerial, OtaCleanupPolicy.shouldMarkTransfer(knowledge: lockKnowledge, caps: caps) {
                otaCleanupFlags.set(serial: serial)
            }
            return .ready
        case .notReady(let code): return .notReady(code)
        default: return .notReady(payload.first ?? 0xFF)
        }
    }

    /// Streams the package to the OTA data characteristic, strictly one write with response after the other, in chunks of
    /// min(500, max write length). Any failure aborts; the device has no resume.
    func otaSendFile(url: URL, size: Int, progress: @escaping @MainActor (Int) -> Void) async throws {
        guard let p = peripheral, let ch = chars[CardProtocol.otaDataCharacteristic], ch.properties.contains(.write) else {
            throw SyncFailure("This device can't be updated from the app")
        }
        let chunk = CardProtocol.otaChunkSize(maxWriteWithResponse: p.maximumWriteValueLength(for: .withResponse))
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let started = Date()
        var sent = 0
        var read = 0
        var lastReport = Date.distantPast
        var chunker = OTAChunker(chunkSize: chunk)
        log("Firmware transfer: \(size) B in chunks of \(chunk) B")

        func write(_ piece: Data) async throws {
            try Task.checkCancellation()
            if disconnected || p.state != .connected { throw SyncFailure("Connection to device lost") }
            if let e = terminalError { throw e }
            do {
                try await step("write:\(CardProtocol.otaDataCharacteristic)", "firmware write", timeout: 10) {
                    p.writeValue(piece, for: ch, type: .withResponse)
                }
            } catch {
                if isCancellationError(error) { throw error }
                if disconnected { throw SyncFailure("Connection to device lost") }
                throw error
            }
            sent += piece.count
            if Date().timeIntervalSince(lastReport) >= 0.2 {
                lastReport = Date()
                progress(sent)
            }
        }

        while read < size {
            try Task.checkCancellation()
            guard let block = try handle.read(upToCount: min(64 * 1024, size - read)), !block.isEmpty else {
                throw SyncFailure("The firmware file ended early")
            }
            read += block.count
            for piece in chunker.push(block) {
                try await write(piece)
            }
        }
        if let tail = chunker.finish() {
            try await write(tail)
        }
        progress(sent)
        let elapsed = max(0.001, Date().timeIntervalSince(started))
        log("Firmware transfer done: \(sent) B in \(Int(elapsed * 1000)) ms (\(String(format: "%.1f", Double(sent) / 1024 / elapsed)) KiB/s)")
    }

    /// `F6 02`: true when the device's MD5 of the staged file matches (`F6 02`), false on `F6 03`, nil when no reply came.
    /// F6 02 is sent once: the OTA notes do not say a second F6 02 on a closed file is harmless. The installer treats a
    /// missing reply like a mismatch and sends the whole part again (F6 01 first, which is safe).
    func otaFinalize() async throws -> Bool? {
        drain(CardProtocol.opOtaPrepare)
        try await send(CardProtocol.encodeOtaFinalize(), scope: .firmware)
        guard let payload = try await wait(CardProtocol.opOtaPrepare, timeout: 60) else { return nil }
        if let serial = targetSerial { otaCleanupFlags.clear(serial: serial) }
        switch FirmwareReply.parse(payload) {
        case .verified: return true
        case .mismatch: return false
        default: throw SyncFailure("Unexpected reply from the device")
        }
    }

    /// `E6 <sel>`: the device sends no reply, drops the link about half a second later and restarts to apply the
    /// package. Returns once the link dropped, or after 10 s without a drop; either way the link is then cut.
    /// A card with the OTA gate (s9w) may answer `e6 <sel> 00`: refused, nothing applied, the link stays up.
    func otaTrigger(target: OtaTarget) async throws -> OtaTriggerOutcome {
        var gated = false
        if lockKnowledge == .lockCapable {
            let caps = await cueCaps()
            gated = caps?.otaGate == true
        }
        let sends = gated ? OtaRefusalPolicy.triggerSends : 1
        for sendNumber in 1...sends {
            drain(CardProtocol.opOtaTrigger)
            do {
                try await send(CardProtocol.encodeOtaTrigger(target: target), scope: .firmware)
            } catch {
                guard disconnected, !isCancellationError(error) else { throw error }
                log("Link dropped while sending E6 (expected)")
            }
            if !gated || disconnected { break }
            let reply = try await wait(CardProtocol.opOtaTrigger, timeout: OtaTriggerReply.refusalWindow)
            guard OtaTriggerReply.isRefusal(payload: reply, selector: target.triggerSelector) else { break }
            if sendNumber == sends {
                log("E6 \(String(format: "%02x", Int(target.triggerSelector))) was refused twice: update not applied")
                return .refused
            }
            log("E6 was refused: asking once more after a short pause")
            try await pause(OtaRefusalPolicy.resendPause)
        }
        await waitForLinkDrop(timeout: 10)
        await disconnect()
        return .applying
    }

    /// An authenticated `F6 02` that closes whatever transfer an interrupted install left open on a card with the OTA
    /// gate. The `F6 03` reply is expected and ignored. Once per link; the card stays silent about it (no red cue).
    func sendOtaCleanup() async {
        otaCleanupDoneThisLink = true
        guard isOpen else { return }
        do {
            drain(CardProtocol.opOtaPrepare)
            try await send(CardProtocol.encodeOtaFinalize(), scope: .firmware)
            let reply = try await wait(CardProtocol.opOtaPrepare, timeout: 3)
            log("OTA cleanup (F6 02): \(reply.map { CardProtocol.hex($0) } ?? "no reply")")
            if reply != nil, let serial = targetSerial { otaCleanupFlags.clear(serial: serial) }
        } catch {
            if !isCancellationError(error) { log("OTA cleanup failed: \(error.localizedDescription)") }
        }
    }

    /// First step after an unlock and before a restart: runs the cleanup when the card's transfer was interrupted.
    func runOtaCleanupIfNeeded() async {
        guard isOpen, lockKnowledge == .lockCapable, let serial = targetSerial, otaCleanupFlags.isSet(serial: serial) else { return }
        let caps = await cueCaps()
        guard OtaCleanupPolicy.shouldRunOnConnect(flagSet: true, knowledge: lockKnowledge, caps: caps,
                                                  doneThisLink: otaCleanupDoneThisLink) else { return }
        log("An earlier firmware transfer was interrupted: closing it on the card")
        await sendOtaCleanup()
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        onState(central.state)
        switch central.state {
        case .poweredOn:
            stepWaiter.complete(tag: "powerOn", .success(()))
        case .unauthorized:
            stepWaiter.resolveAny(.failure(SyncFailure("Bluetooth access is off (Settings → OpenCardMic)")))
        case .poweredOff:
            stepWaiter.resolveAny(.failure(SyncFailure("Bluetooth is off")))
        case .unsupported:
            stepWaiter.resolveAny(.failure(SyncFailure("Bluetooth LE isn't supported")))
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let list = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        for p in list {
            discovered[p.identifier] = p
            log(NotifyLines.restored(id: p.identifier.uuidString, peripheralState: "\(p.state.rawValue)",
                                     services: p.services?.count ?? 0, appState: appStateName()))
        }
        log("Bluetooth state restored, peripherals: \(list.count)")
        if let id = RestorePolicy.choose(restored: list.map { $0.identifier }, stored: storedPeripheralID()),
           let p = list.first(where: { $0.identifier == id }) {
            adoptRestored(p)
        }
        onRestore?()
    }

    /// The restored stored device becomes the current peripheral at once, so its callbacks are not rejected; when it is
    /// still connected its characteristics and the 6e400002 subscription are checked (and restored if needed).
    private func adoptRestored(_ p: CBPeripheral) {
        peripheral = p
        p.delegate = self
        disconnected = p.state != .connected
        log("Restored device is the current peripheral (state=\(appStateName()), connected=\(p.state == .connected ? "yes" : "no"))")
        guard p.state == .connected else { return }
        restoredAdopt = true
        let svcUUID = CBUUID(string: CardProtocol.serviceUUID)
        if let svc = p.services?.first(where: { $0.uuid == svcUUID }) {
            if svc.characteristics == nil {
                p.discoverCharacteristics(nil, for: svc)
            } else {
                for ch in svc.characteristics ?? [] { chars[ch.uuid.uuidString.uppercased()] = ch }
                checkNotifying(p)
            }
        } else {
            p.discoverServices([svcUUID])
        }
    }

    private func checkNotifying(_ p: CBPeripheral) {
        restoredAdopt = false
        for n in [2, 6] {
            guard let ch = chars[CardProtocol.char(n)] else { continue }
            log(NotifyLines.state(uuid: ch.uuid.uuidString, notifying: ch.isNotifying, error: nil, appState: appStateName()))
            if !ch.isNotifying {
                log("Re-subscribing 000\(n)")
                p.setNotifyValue(true, for: ch)
            }
        }
    }

    private func isCurrent(_ p: CBPeripheral) -> Bool {
        return peripheral === p
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        log(NotifyLines.connected(appState: appStateName(), current: isCurrent(peripheral)))
        guard isCurrent(peripheral) else { return }
        stepWaiter.complete(tag: "connect", .success(()))
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        log("Connect failed callback: state=\(appStateName()) current=\(isCurrent(peripheral) ? "yes" : "no") error=\(error?.localizedDescription ?? "none")")
        guard isCurrent(peripheral) else { return }
        disconnected = true
        stepWaiter.complete(tag: "connect", .failure(error ?? SyncFailure("Couldn't connect")))
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        log(WakeLines.disconnect(state: appStateName(), error: error?.localizedDescription, current: isCurrent(peripheral)))
        guard isCurrent(peripheral) else { return }
        let wasOpen = isOpen
        disconnected = true
        isOpen = false
        streamModeSet = false
        log("BLE link dropped\(error.map { ": \($0.localizedDescription)" } ?? "")")
        stepWaiter.resolveAny(.failure(SyncFailure("The device disconnected")))
        disconnectWaiter.complete(tag: "disconnect", .success(()))
        dropWaiter.complete(tag: "drop", .success(()))
        failAllWaiters()
        if wasOpen { onLinkLost?() }
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard isCurrent(peripheral) else { return }
        stepWaiter.complete(tag: "services", error.map { .failure($0) } ?? .success(()))
        if restoredAdopt, error == nil,
           let svc = peripheral.services?.first(where: { $0.uuid == CBUUID(string: CardProtocol.serviceUUID) }) {
            peripheral.discoverCharacteristics(nil, for: svc)
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        guard isCurrent(peripheral), service.uuid == CBUUID(string: CardProtocol.serviceUUID) else { return }
        if error == nil {
            for ch in service.characteristics ?? [] {
                chars[ch.uuid.uuidString.uppercased()] = ch
            }
        }
        stepWaiter.complete(tag: "characteristics", error.map { .failure($0) } ?? .success(()))
        if restoredAdopt, error == nil { checkNotifying(peripheral) }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard isCurrent(peripheral) else { return }
        let key = characteristic.uuid.uuidString.uppercased()
        log(NotifyLines.state(uuid: key, notifying: characteristic.isNotifying, error: error?.localizedDescription, appState: appStateName()))
        stepWaiter.complete(tag: "subscribe:\(key)", error.map { .failure($0) } ?? .success(()))
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard isCurrent(peripheral) else { return }
        let key = characteristic.uuid.uuidString.uppercased()
        stepWaiter.complete(tag: "write:\(key)", error.map { .failure($0) } ?? .success(()))
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard isCurrent(peripheral) else {
            if rejectedThrottle.allow(at: Date()) {
                log(WakeLines.rejected(uuid: characteristic.uuid.uuidString, state: appStateName()))
            }
            return
        }
        // Frame first: a heartbeat does its own work (missed-beat count, reconcile) without the generic throttle; every
        // other update only then counts as a plain wake.
        handledHeartbeat = false
        let key = characteristic.uuid.uuidString.uppercased()
        let kind = WakeRouting.kind(forCharacteristic: key, feedback: CardProtocol.char(2), fileData: CardProtocol.char(6),
                                    liveAudio: CardProtocol.char(4))
        defer {
            // Bulk file data and live audio are not wakes while the app is active or a transfer keeps it busy.
            if !handledHeartbeat,
               WakeRouting.signalsWake(kind, appActive: appIsActive(), transferRunning: fileSink != nil) {
                onAnyUpdate?()
            }
        }
        if let error = error {
            log("Notification error: \(error.localizedDescription)")
            return
        }
        guard let value = characteristic.value else { return }
        if key == CardProtocol.char(6) {
            fileSink?(value)
        } else if key == CardProtocol.char(4) {
            onLivePacket?([UInt8](value))
        } else if key == CardProtocol.char(2) {
            handleFeedback([UInt8](value))
        }
    }

    private func handleFeedback(_ bytes: [UInt8]) {
        if bytes.isEmpty { return }
        if let text = CardProtocol.parseButtonFrame(bytes) {
            log("<- button: \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
            return
        }
        let op = bytes[0]
        let payload = Array(bytes.dropFirst())
        if op == HeartbeatProtocol.opHeartbeat {
            if let hb = HeartbeatFrame.parse(payload) {
                handledHeartbeat = true
                onHeartbeat?(hb)
            }
            return
        }
        if op == CardProtocol.opStartRecord || op == CardProtocol.opRecordControl {
            log("<- raw \(CardProtocol.hex(Array(bytes.prefix(40)))) (\(op == CardProtocol.opStartRecord ? "01" : "02"): "
                + "transaction \(requestsInFlight.isInFlight(op) ? "in flight" : "none"), waiter \(opWaiter(op).isPending ? "pending" : "none"))")
        }
        if op == CardProtocol.opStartRecord,
           RecordFrameClassifier.classify(inFlight: requestsInFlight.isInFlight(op), waiterPending: opWaiter(op).isPending) == .deviceNotice {
            if let notice = CardProtocol.parseRecordingStoppedNotice(payload) {
                log("<- device stopped recording \(notice.filename ?? "?")")
                lastRecordState = RecordStateReport(state: notice.state ?? .idle, durationS: nil, filename: nil)
                lastRecordStateAt = Date()
                onDeviceStoppedRecording?(notice)
            } else {
                log("<- unexpected 01 frame \(CardProtocol.hex(Array(bytes.prefix(40))))")
            }
            return
        }
        if op == CardProtocol.opRecordControl,
           let stopped = RecordStopClassifier.fromControlFrame(payload: payload, inFlight: requestsInFlight.isInFlight(op),
                                                               waiterPending: opWaiter(op).isPending) {
            log("<- device stop completion \(stopped.filename ?? "?") \(stopped.durationS.map { "\($0) s" } ?? "")")
            onRecordingStopCompleted?(stopped)
            return
        }
        if op == CardProtocol.opRecordState {
            lastRecordState = CardProtocol.parseRecordState(payload)
            lastRecordStateAt = Date()
            log("<- record-state \(CardProtocol.hex(bytes))")
            if let st = lastRecordState { onRecordStateFrame?(st) }
            return
        }
        let shown = bytes.count > 40 ? Array(bytes[0..<40]) : bytes
        log("<- \(CardProtocol.hex(shown))\(bytes.count > 40 ? " … (\(bytes.count) B)" : "")")
        if let frame = LiveTelemetry.parse(op: op, payload: payload) { onLiveFrame?(frame) }
        deliver(op, payload)
    }
}

extension CardSession: CardLockTransport {
    func exchange(_ frame: [UInt8], reply: UInt8, timeout: Double) async throws -> [UInt8]? {
        drain(reply)
        let lockOps: Set<UInt8> = [CardLock.opProvision, CardLock.opChallenge, CardLock.opAuth]  // A8 and A3 need no scope
        try await send(frame, scope: lockOps.contains(frame[0]) ? .lock : .read)
        return try await wait(reply, timeout: timeout)
    }
}
