import Foundation
import CoreBluetooth

struct SyncFailure: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { return message }
}

/// One advertisement seen while scanning. `serial` is set only when the manufacturer data decodes to a
/// known client id AND carries a valid serial; a name alone never produces a serial.
struct ScanHit {
    let id: UUID
    let name: String
    let serial: String?
    let rssi: Int
}

@MainActor
final class CardSession: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private let logger: @MainActor (String) -> Void
    private let onState: @MainActor (CBManagerState) -> Void

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var chars: [String: CBCharacteristic] = [:]
    private(set) var disconnected = false

    private var stepCont: CheckedContinuation<Void, Error>?
    private var stepToken = 0
    private var terminalError: Error?
    private var seenAdvertised = Set<UUID>()

    private var scanCont: CheckedContinuation<UUID?, Never>?
    private var scanToken = 0
    private var scanSeen = 0
    private var scanHandler: (@MainActor (ScanHit) -> Bool)?
    private var discovered: [UUID: CBPeripheral] = [:]

    private var queues: [UInt8: [[UInt8]]] = [:]
    private var waiters: [UInt8: (id: Int, cont: CheckedContinuation<[UInt8]?, Never>)] = [:]
    private var waiterSeq = 0

    private var fileSink: (([UInt8]) -> Void)?
    private var liveBytes = 0
    private var logBytes = 0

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
            central = CBCentralManager(delegate: self, queue: DispatchQueue.main, options: nil)
        }
    }

    /// Clears everything that belongs to a previous operation (the manager is kept).
    func resetForNewOperation() {
        terminalError = nil
        stepToken += 1
        if let k = stepCont {
            stepCont = nil
            k.resume(throwing: SyncFailure("Прекъснато"))
        }
        failAllWaiters()
        queues = [:]
        fileSink = nil
        chars = [:]
        peripheral = nil
        disconnected = false
        finishScan(nil)
    }

    /// Stops a running scan; `scan` then returns nil.
    func cancelScan() {
        finishScan(nil)
    }

    /// Chooses the peripheral (seen in the last scan) that `connectAndOpen` will use.
    func select(_ id: UUID) throws {
        guard let p = discovered[id] else {
            throw SyncFailure("Картата вече не е в обхват")
        }
        peripheral = p
        p.delegate = self
    }

    private func log(_ s: String) {
        logger(s)
    }

    private func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    // MARK: single pending step (power-on, connect, discovery, subscribe, write)

    private func step(_ what: String, timeout: Double, _ start: () -> Void) async throws {
        if let e = terminalError { throw e }
        stepToken += 1
        let token = stepToken
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            self.stepCont = c
            start()
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self = self, self.stepToken == token, let k = self.stepCont else { return }
                self.stepCont = nil
                let error = SyncFailure("Изтече времето: \(what)")
                self.terminalError = error
                k.resume(throwing: error)
            }
        }
    }

    private func completeStep(_ result: Result<Void, Error>) {
        guard let k = stepCont else { return }
        stepCont = nil
        k.resume(with: result)
    }

    // MARK: waiting for notifications per opcode

    private func deliver(_ op: UInt8, _ payload: [UInt8]) {
        if let w = waiters[op] {
            waiters[op] = nil
            w.cont.resume(returning: payload)
        } else {
            var q = queues[op] ?? []
            q.append(payload)
            queues[op] = q
        }
    }

    private func drain(_ op: UInt8) {
        queues[op] = nil
    }

    private func wait(_ op: UInt8, timeout: Double) async -> [UInt8]? {
        if var q = queues[op], !q.isEmpty {
            let first = q.removeFirst()
            queues[op] = q
            return first
        }
        if disconnected { return nil }
        waiterSeq += 1
        let id = waiterSeq
        return await withCheckedContinuation { (c: CheckedContinuation<[UInt8]?, Never>) in
            if let old = self.waiters[op] {
                old.cont.resume(returning: nil)
            }
            self.waiters[op] = (id: id, cont: c)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self = self, let w = self.waiters[op], w.id == id else { return }
                self.waiters[op] = nil
                w.cont.resume(returning: nil)
            }
        }
    }

    private func failAllWaiters() {
        let pending = waiters
        waiters = [:]
        for (_, w) in pending {
            w.cont.resume(returning: nil)
        }
    }

    // MARK: Bluetooth power

    func ensurePoweredOn() async throws {
        startManager()
        guard let c = central else {
            throw SyncFailure("Bluetooth не е наличен")
        }
        switch c.state {
        case .poweredOn:
            return
        case .unknown, .resetting:
            try await step("Bluetooth", timeout: 8) {}
        case .poweredOff:
            throw SyncFailure("Bluetooth е изключен")
        case .unauthorized:
            throw SyncFailure("Няма разрешение за Bluetooth (Настройки → OpenCardMic)")
        case .unsupported:
            throw SyncFailure("Bluetooth LE не се поддържа")
        @unknown default:
            throw SyncFailure("Bluetooth не е готов")
        }
    }

    // MARK: scan

    /// Scans until `onHit` returns true (the matching peripheral's id is returned), the timeout passes,
    /// or `cancelScan` is called (both return nil). Every discovered peripheral is retained for `select`.
    func scan(timeout: Double, onHit: @escaping @MainActor (ScanHit) -> Bool) async throws -> UUID? {
        try await ensurePoweredOn()
        finishScan(nil)
        scanHandler = onHit
        scanSeen = 0
        seenAdvertised = []
        discovered = [:]
        scanToken += 1
        let token = scanToken
        let found: UUID? = await withCheckedContinuation { (c: CheckedContinuation<UUID?, Never>) in
            self.scanCont = c
            self.central?.scanForPeripherals(withServices: nil,
                                             options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self = self, self.scanToken == token else { return }
                self.finishScan(nil)
            }
        }
        scanHandler = nil
        log("Сканиране приключи, видени устройства: \(scanSeen)")
        return found
    }

    private func finishScan(_ id: UUID?) {
        guard let c = scanCont else { return }
        scanCont = nil
        central?.stopScan()
        c.resume(returning: id)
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
            log("Реклама: local=\(localName ?? "—") name=\(peripheral.name ?? "—") mfr=\(hex) id \(peripheral.identifier.uuidString)")
        }
        guard scanCont != nil, let handler = scanHandler else { return }
        var serial: String? = nil
        if let md = mdData,
           let adv = CardProtocol.decodeManufacturer([UInt8](md)),
           adv.known {
            serial = CardMatcher.normalizeSerial(adv.serial)
        }
        discovered[peripheral.identifier] = peripheral
        let rssiValue = RSSI.intValue == 127 ? -127 : RSSI.intValue
        let hit = ScanHit(id: peripheral.identifier,
                          name: name ?? "AI Note",
                          serial: serial,
                          rssi: rssiValue)
        if handler(hit) {
            log("Избрано устройство \(hit.name) SN \(serial ?? "—") rssi \(rssiValue) id \(peripheral.identifier.uuidString)")
            finishScan(peripheral.identifier)
        }
    }

    // MARK: connect + open

    func connectAndOpen(attempts: Int = 3) async throws {
        guard let p = peripheral else { throw SyncFailure("Няма избрана карта") }
        var last: Error = SyncFailure("Няма връзка с картата")
        for i in 1...attempts {
            do {
                log("Свързване, опит \(i)/\(attempts)")
                try await connectOnce(p)
                try await openSession(p)
                return
            } catch {
                last = error
                log("Опитът \(i) е неуспешен: \(error.localizedDescription)")
                failAllWaiters()
                try await cancelAndWait(p)
                // The link is confirmed down, so no late callback from it can arrive: a timeout no longer
                // poisons the next attempt.
                terminalError = nil
                if i < attempts {
                    await pause(1)
                }
            }
        }
        throw last
    }

    private func cancelAndWait(_ p: CBPeripheral) async throws {
        if p.state == .disconnected {
            disconnected = true
            return
        }
        disconnected = false
        central?.cancelPeripheralConnection(p)
        let deadline = Date().addingTimeInterval(5)
        while !disconnected && p.state != .disconnected {
            if Date() > deadline {
                throw SyncFailure("Изтече времето: прекъсване на връзката")
            }
            await pause(0.05)
        }
    }

    private func connectOnce(_ p: CBPeripheral) async throws {
        disconnected = false
        chars = [:]
        queues = [:]
        try await step("свързване", timeout: 10) {
            self.central?.connect(p, options: nil)
        }
        log("Свързан")
    }

    private func openSession(_ p: CBPeripheral) async throws {
        let svcUUID = CBUUID(string: CardProtocol.serviceUUID)
        try await step("откриване на услуги", timeout: 6) {
            p.discoverServices([svcUUID])
        }
        guard let svc = p.services?.first(where: { $0.uuid == svcUUID }) else {
            throw SyncFailure("Не е намерена услугата 6e400001")
        }
        try await step("откриване на характеристики", timeout: 6) {
            p.discoverCharacteristics(nil, for: svc)
        }
        for key in [2, 3, 6] where chars[CardProtocol.char(key)] == nil {
            throw SyncFailure("Липсва характеристика 6e40000\(key)")
        }

        let plan: [(Int, Bool)] = [(2, true), (6, true), (4, false), (7, false)]
        for (n, required) in plan {
            guard let ch = chars[CardProtocol.char(n)] else {
                if required { throw SyncFailure("Липсва характеристика 6e40000\(n)") }
                continue
            }
            do {
                try await step("абониране 000\(n)", timeout: 4) {
                    p.setNotifyValue(true, for: ch)
                }
            } catch {
                if required || terminalError != nil || disconnected { throw error }
                log("Незадължителна 000\(n) не е абонирана: \(error.localizedDescription)")
            }
        }

        log("MTU: write withResponse \(p.maximumWriteValueLength(for: .withResponse)), withoutResponse \(p.maximumWriteValueLength(for: .withoutResponse)) (ATT MTU ≈ withoutResponse + 3)")
        drain(CardProtocol.opBind)
        try await send(CardProtocol.encodeBind())
        if await wait(CardProtocol.opBind, timeout: 3) == nil {
            throw SyncFailure("Няма отговор на bind (0B 01)")
        }
        log("Bind отговор получен")
        await pause(0.5)
        try await send(CardProtocol.encodeRtc(UInt32(Date().timeIntervalSince1970)))
    }

    func disconnect() async {
        finishScan(nil)
        central?.stopScan()
        fileSink = nil
        if let p = peripheral {
            central?.cancelPeripheralConnection(p)
        }
        failAllWaiters()
        if let p = peripheral, p.state != .disconnected, !disconnected {
            let deadline = Date().addingTimeInterval(3)
            while !disconnected && Date() < deadline {
                await pause(0.05)
            }
        } else {
            await pause(0.1)
        }
        log("Прекъсната връзка с картата")
    }

    // MARK: sending (the only path to characteristic 0003)

    private func send(_ frame: [UInt8]) async throws {
        if let e = terminalError { throw e }
        try CardProtocol.validate(frame)
        guard let p = peripheral, let ch = chars[CardProtocol.char(3)] else {
            throw SyncFailure("Няма връзка за запис")
        }
        let wantNoResponse = frame[0] == CardProtocol.opBind || frame[0] == CardProtocol.opRtc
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
        if order.isEmpty { throw SyncFailure("Характеристика 0003 не поддържа запис") }
        log("-> \(CardProtocol.hex(frame))")
        for (i, writeType) in order.enumerated() {
            do {
                // Fetch frames are 21 bytes ("04 13 <19-char name>"); with ATT MTU 23 the unacknowledged limit is 20,
                // so only the chosen write type's own limit applies (a with-response write may use a long write).
                let limit = p.maximumWriteValueLength(for: writeType)
                if frame.count > p.maximumWriteValueLength(for: .withoutResponse) {
                    log("Внимание: кадър \(frame.count) B > лимита без отговор \(p.maximumWriteValueLength(for: .withoutResponse)) B")
                }
                if frame.count > limit {
                    throw SyncFailure("Кадърът (\(frame.count) байта) е над лимита за запис (\(limit))")
                }
                if writeType == .withResponse {
                    try await step("запис", timeout: 3) {
                        p.writeValue(Data(frame), for: ch, type: .withResponse)
                    }
                } else {
                    let deadline = Date().addingTimeInterval(3)
                    while !p.canSendWriteWithoutResponse {
                        if disconnected || p.state != .connected {
                            throw SyncFailure("Връзката с картата прекъсна")
                        }
                        if Date() > deadline {
                            throw SyncFailure("Изтече времето: опашката за запис е пълна")
                        }
                        await pause(0.01)
                    }
                    p.writeValue(Data(frame), for: ch, type: .withoutResponse)
                    await pause(0.05)
                }
                return
            } catch {
                if terminalError != nil || disconnected { throw error }
                if i == order.count - 1 { throw error }
                log("Записът не успя (\(error.localizedDescription)), опитвам другия тип")
            }
        }
    }

    // MARK: high-level operations

    func deviceInfo() async throws -> DeviceInfo {
        drain(CardProtocol.opDeviceInfo)
        try await send(CardProtocol.encodeSimple(CardProtocol.opDeviceInfo))
        guard let payload = await wait(CardProtocol.opDeviceInfo, timeout: 3) else {
            throw SyncFailure("Няма отговор на 24 (информация за картата)")
        }
        guard let info = CardProtocol.parseDeviceInfo(payload) else {
            throw SyncFailure("Прекалено къс отговор на 24: \(CardProtocol.hex(payload))")
        }
        return info
    }

    func listFiles() async throws -> [FileEntry] {
        drain(CardProtocol.opList)
        try await send(CardProtocol.encodeList())
        guard var payload = await wait(CardProtocol.opList, timeout: 3) else {
            throw SyncFailure("Няма отговор на 03 (списък файлове)")
        }
        var entries: [FileEntry] = []
        while true {
            let page = CardProtocol.parseFileListPage(payload)
            log("Списък 03: \(payload.count) байта, записи \(page.count), пресечен \(page.truncated)")
            guard !page.truncated else {
                throw SyncFailure("Пресечен списък 03 (\(payload.count) байта); вероятно BLE MTU")
            }
            entries.append(contentsOf: page.entries)
            if page.count < CardProtocol.pageSize {
                break
            }
            guard let next = await wait(CardProtocol.opList, timeout: 0.8) else { break }
            payload = next
        }
        return entries
    }

    func selectBleChannel() async throws {
        drain(CardProtocol.opChannel)
        try await send(CardProtocol.encodeChannelBle())
        if await wait(CardProtocol.opChannel, timeout: 2) == nil {
            log("Няма отговор на 0A 00 (продължавам)")
        }
    }

    final class TransferState {
        var received = 0
        var last = Date()
        var writeError: Error?
    }

    func fetch(name: String,
               expectedSize: Int?,
               dest: URL,
               progress: @escaping @MainActor (Int) -> Void) async throws {
        let fm = FileManager.default
        let part = dest.appendingPathExtension("part")
        try? fm.removeItem(at: part)
        guard fm.createFile(atPath: part.path, contents: nil) else {
            throw SyncFailure("Не мога да създам файл \(part.lastPathComponent)")
        }
        let fh = try FileHandle(forWritingTo: part)
        let state = TransferState()
        let startedAt = Date()
        fileSink = { bytes in
            do {
                try fh.write(contentsOf: Data(bytes))
            } catch {
                state.writeError = error
            }
            state.received += bytes.count
            state.last = Date()
            progress(state.received)
        }

        do {
            drain(CardProtocol.opFetch)
            try await send(try CardProtocol.encodeFetch(name))
            guard let first = await wait(CardProtocol.opFetch, timeout: 3), let firstStatus = first.first else {
                throw SyncFailure("Няма отговор на 04")
            }
            if firstStatus == 0 {
                throw SyncFailure("Картата отказа файла (04 00)")
            }
            state.last = Date()
            var done = firstStatus == 2
            while !done {
                if let r = await wait(CardProtocol.opFetch, timeout: 0.5) {
                    let status = r.first ?? 0
                    if status == 0 {
                        throw SyncFailure("Картата съобщи грешка (04 00) след \(state.received) байта")
                    }
                    if status == 2 { done = true }
                } else {
                    if disconnected {
                        throw SyncFailure("Връзката прекъсна след \(state.received) байта")
                    }
                    if Date().timeIntervalSince(state.last) > 5 {
                        throw SyncFailure("Прехвърлянето заседна: 5 s без данни след \(state.received) байта")
                    }
                }
                if let e = state.writeError { throw e }
            }
            await pause(0.3)
        } catch {
            fileSink = nil
            try? fh.close()
            try? fm.removeItem(at: part)
            throw error
        }
        fileSink = nil
        try? fh.close()
        if let e = state.writeError {
            try? fm.removeItem(at: part)
            throw e
        }
        let elapsed = max(0.001, Date().timeIntervalSince(startedAt))
        let kbps = Double(state.received) / 1024.0 / elapsed
        log("Fetch край: получени \(state.received) B, очаквани \(expectedSize.map { String($0) } ?? "?"), \(String(format: "%.1f", elapsed)) s, \(String(format: "%.1f", kbps)) KB/s")
        if let expected = expectedSize, state.received != expected {
            try? fm.removeItem(at: part)
            throw SyncFailure("Грешен размер: получени \(state.received), очаквани \(expected)")
        }
        try? fm.removeItem(at: dest)
        try fm.moveItem(at: part, to: dest)
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        onState(central.state)
        switch central.state {
        case .poweredOn:
            completeStep(.success(()))
        case .unauthorized:
            completeStep(.failure(SyncFailure("Няма разрешение за Bluetooth (Настройки → OpenCardMic)")))
        case .poweredOff:
            completeStep(.failure(SyncFailure("Bluetooth е изключен")))
        case .unsupported:
            completeStep(.failure(SyncFailure("Bluetooth LE не се поддържа")))
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        completeStep(.success(()))
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        disconnected = true
        completeStep(.failure(error ?? SyncFailure("Неуспешно свързване")))
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        disconnected = true
        log("BLE връзката прекъсна\(error.map { ": \($0.localizedDescription)" } ?? "")")
        completeStep(.failure(SyncFailure("Връзката с картата прекъсна")))
        failAllWaiters()
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error {
            completeStep(.failure(error))
        } else {
            completeStep(.success(()))
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        if let error = error {
            completeStep(.failure(error))
            return
        }
        for ch in service.characteristics ?? [] {
            chars[ch.uuid.uuidString.uppercased()] = ch
        }
        completeStep(.success(()))
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error = error {
            completeStep(.failure(error))
        } else {
            completeStep(.success(()))
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error = error {
            completeStep(.failure(error))
        } else {
            completeStep(.success(()))
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error = error {
            log("Грешка при нотификация: \(error.localizedDescription)")
            return
        }
        let bytes = [UInt8](characteristic.value ?? Data())
        let key = characteristic.uuid.uuidString.uppercased()
        if key == CardProtocol.char(6) {
            fileSink?(bytes)
        } else if key == CardProtocol.char(2) {
            handleFeedback(bytes)
        } else if key == CardProtocol.char(4) {
            liveBytes += bytes.count
        } else if key == CardProtocol.char(7) {
            logBytes += bytes.count
        }
    }

    private func handleFeedback(_ bytes: [UInt8]) {
        if bytes.isEmpty { return }
        if let text = CardProtocol.parseButtonFrame(bytes) {
            log("<- бутон: \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
            return
        }
        let op = bytes[0]
        let payload = Array(bytes.dropFirst())
        if op == CardProtocol.opRecordState {
            log("<- record-state \(CardProtocol.hex(bytes))")
            return
        }
        let shown = bytes.count > 40 ? Array(bytes[0..<40]) : bytes
        log("<- \(CardProtocol.hex(shown))\(bytes.count > 40 ? " … (\(bytes.count) B)" : "")")
        deliver(op, payload)
    }
}
