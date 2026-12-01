import Foundation
import SwiftUI
import UIKit
import CoreBluetooth

private struct SyncOutcome {
    var bleSkipped = false
    var cardFound = true
    var downloaded = 0
    var failed = 0
    var bleError: String?
}

@MainActor
final class SyncController: ObservableObject {
    private static let tokenAccount = "server-token"
    private static let scanSeconds = 12.0

    // MARK: published state

    @Published private(set) var serverConfig: ServerConfig?
    @Published private(set) var serverStatus: ServerStatus
    @Published private(set) var setupError: String?
    @Published private(set) var cameraAccess: CameraAccess

    @Published var autoSync: Bool {
        didSet {
            defaults.set(autoSync, forKey: "autoSync")
            updateTimer()
        }
    }

    @Published private(set) var pairedCards: [PairedCard]
    @Published private(set) var selectedSerial: String?
    @Published private(set) var cardMeta: [String: CardMeta]
    @Published private(set) var addPhase: AddPhase?
    @Published private(set) var bluetooth: BluetoothStatus = .notStarted
    @Published private(set) var bluetoothRestricted = false
    @Published private(set) var cardMissing = false

    @Published private(set) var runMode: RunMode?
    @Published private(set) var status = "Done"
    @Published private(set) var transfer: TransferProgress?
    @Published private(set) var rows: [RecordingRow] = []
    @Published private(set) var pendingUploadCount = 0
    @Published private(set) var lastSync: Date?
    @Published private(set) var lastSyncOK: Bool
    @Published private(set) var lastSyncText = "—"
    @Published private(set) var logLines: [String] = []

    var running: Bool { return runMode != nil }
    var selectedCard: PairedCard? { return pairedCards.first { $0.serial == selectedSerial } }
    var selectedMeta: CardMeta? { return selectedSerial.flatMap { cardMeta[$0] } }

    var homeState: HomeState {
        if let phase = addPhase { return .adding(phase) }
        switch bluetooth {
        case .off: return .bluetoothOff
        case .denied: return .bluetoothDenied
        case .unsupported: return .bluetoothUnsupported
        default: break
        }
        guard let card = selectedCard else { return .noCard }
        if bluetooth == .preparing || bluetooth == .notStarted { return .preparing }
        if runMode == .sync { return .syncing }
        if cardMissing { return .cardMissing(card.name) }
        return .idle
    }

    // MARK: private state

    private let defaults = UserDefaults.standard
    private var timer: Timer?
    private var foreground = true
    private var cachedSession: CardSession?

    private var addToken = 0
    private var addCandidates: [String: Candidate] = [:]
    private var serverCheckToken = 0

    private var rate = TransferRate()
    private var uploadCont: AsyncStream<URL>.Continuation?
    private var uploadTask: Task<Void, Never>?
    private var queuedPaths = Set<String>()
    private var uploadsAborted = false
    private var uploadOK = 0
    private var uploadFail = 0

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private var session: CardSession {
        if let s = cachedSession { return s }
        let s = CardSession(log: { [weak self] message in
            self?.log(message)
        }, onState: { [weak self] state in
            self?.handleBluetoothState(state)
        })
        cachedSession = s
        return s
    }

    // MARK: init

    init() {
        let d = UserDefaults.standard

        var cards: [PairedCard] = []
        if let data = d.data(forKey: "pairedCards"),
           let decoded = try? JSONDecoder().decode([PairedCard].self, from: data) {
            cards = decoded
        }
        self.pairedCards = cards
        let savedSelected = d.string(forKey: "selectedSerial")
        if let s = savedSelected, cards.contains(where: { $0.serial == s }) {
            self.selectedSerial = s
        } else {
            self.selectedSerial = cards.first?.serial
        }
        var meta: [String: CardMeta] = [:]
        if let data = d.data(forKey: "cardMeta"),
           let decoded = try? JSONDecoder().decode([String: CardMeta].self, from: data) {
            meta = decoded
        }
        self.cardMeta = meta

        var config: ServerConfig? = nil
        if let url = d.string(forKey: "server.url"), !url.isEmpty,
           let token = KeychainStore.read(account: SyncController.tokenAccount), !token.isEmpty {
            let name = d.string(forKey: "server.name") ?? ""
            config = ServerConfig(url: url,
                                  token: token,
                                  name: name.isEmpty ? (URLComponents(string: url)?.host ?? url) : name)
        }
        self.serverConfig = config
        self.serverStatus = config == nil ? .notConfigured : .checking
        self.cameraAccess = CameraAccess.current

        if let saved = d.object(forKey: "autoSync") as? Bool {
            self.autoSync = saved
        } else {
            self.autoSync = true
        }
        self.lastSync = d.object(forKey: "lastSync") as? Date
        self.lastSyncOK = d.bool(forKey: "lastSyncOK")

        d.removeObject(forKey: "serverURL")
        d.removeObject(forKey: "uploadedNames")
        d.removeObject(forKey: "cardUUID")

        refreshPending()
        mergePendingRows()
        if !cards.isEmpty {
            startBluetooth()
        }
        updateTimer()
        if config != nil {
            Task { [weak self] in
                await self?.checkAndFlush()
            }
        }
    }

    // MARK: log

    func log(_ message: String) {
        let line = SyncController.timeFormatter.string(from: Date()) + " " + message
        print(line)
        logLines.append(line)
        if logLines.count > 400 {
            logLines.removeFirst(logLines.count - 400)
        }
    }

    func copyLog() {
        UIPasteboard.general.string = logLines.joined(separator: "\n")
    }

    // MARK: lifecycle

    func setForeground(_ value: Bool) {
        let cameForward = value && !foreground
        foreground = value
        updateTimer()
        if cameForward {
            refreshBluetooth()
            cameraAccess = CameraAccess.current
            if autoSync { syncNow() }
        }
    }

    private func updateTimer() {
        timer?.invalidate()
        timer = nil
        guard autoSync, foreground else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 180, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.syncNow()
            }
        }
    }

    func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    // MARK: server config

    @discardableResult
    func applySetup(_ uri: String) -> Bool {
        switch SetupURI.parse(uri) {
        case .success(let cfg):
            return setServer(cfg)
        case .failure(let error):
            setupError = error.localizedDescription
            log("Setup rejected: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    func saveManualServer(url: String, token: String, name: String) -> Bool {
        switch SetupURI.makeConfig(url: url, token: token, name: name) {
        case .success(let cfg):
            return setServer(cfg)
        case .failure(let error):
            setupError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func setServer(_ cfg: ServerConfig) -> Bool {
        if running && serverConfig != nil {
            setupError = "Wait for the current sync to finish"
            return false
        }
        guard KeychainStore.write(cfg.token, account: SyncController.tokenAccount) else {
            setupError = "Couldn't save the key to the Keychain"
            return false
        }
        let old = serverConfig
        serverConfig = cfg
        defaults.set(cfg.url, forKey: "server.url")
        defaults.set(cfg.name, forKey: "server.name")
        if old?.url != cfg.url {
            clearUploadedCaches()
        }
        setupError = nil
        serverStatus = .checking
        log("Server: \(cfg.name) \(cfg.url)")
        Task { [weak self] in
            await self?.checkAndFlush()
        }
        return true
    }

    func clearServer() {
        serverCheckToken += 1
        serverConfig = nil
        serverStatus = .notConfigured
        defaults.removeObject(forKey: "server.url")
        defaults.removeObject(forKey: "server.name")
        KeychainStore.delete(account: SyncController.tokenAccount)
        clearUploadedCaches()
    }

    func clearSetupError() {
        setupError = nil
    }

    func setCameraAccess(_ value: CameraAccess) {
        cameraAccess = value
    }

    func recheckServer() {
        Task { [weak self] in
            await self?.checkAndFlush()
        }
    }

    private func checkAndFlush() async {
        let state = await checkServer()
        if state.isOK && pendingUploadCount > 0 {
            retryUploads()
        }
    }

    @discardableResult
    private func checkServer() async -> ServerStatus {
        guard let cfg = serverConfig else {
            serverStatus = .notConfigured
            return .notConfigured
        }
        serverCheckToken += 1
        let token = serverCheckToken
        serverStatus = .checking
        let up = Uploader(config: cfg)
        var result: ServerStatus
        if await up.ping() {
            switch await up.health() {
            case .ok: result = .ok(cfg.name)
            case .unauthorized: result = .unauthorized
            case .unreachable: result = .unreachable
            }
        } else {
            result = .unreachable
        }
        if token == serverCheckToken && serverConfig == cfg {
            serverStatus = result
            log("Server: \(result)")
        }
        return result
    }

    private func clearUploadedCaches() {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("uploadedNames.") {
            defaults.removeObject(forKey: key)
        }
    }

    // MARK: bluetooth

    private func startBluetooth() {
        switch CBManager.authorization {
        case .denied:
            bluetooth = .denied
            bluetoothRestricted = false
            return
        case .restricted:
            bluetooth = .denied
            bluetoothRestricted = true
            return
        default:
            break
        }
        if !session.hasManager {
            bluetooth = .preparing
        }
        session.startManager()
    }

    private func refreshBluetooth() {
        if let state = session.managerState {
            handleBluetoothState(state)
        } else if !pairedCards.isEmpty {
            startBluetooth()
        }
    }

    private func handleBluetoothState(_ state: CBManagerState) {
        let previous = bluetooth
        switch state {
        case .unknown, .resetting:
            bluetooth = .preparing
        case .poweredOn:
            bluetooth = .ready
            bluetoothRestricted = false
        case .poweredOff:
            bluetooth = .off
        case .unauthorized:
            bluetooth = .denied
            bluetoothRestricted = CBManager.authorization == .restricted
        case .unsupported:
            bluetooth = .unsupported
        @unknown default:
            bluetooth = .preparing
        }
        if previous != bluetooth {
            log("Bluetooth: \(bluetooth)")
        }
        if bluetoothUnavailable && addPhase != nil {
            cancelAddCard()
        }
        if bluetooth == .ready && (previous == .off || previous == .denied)
            && !pairedCards.isEmpty && foreground && autoSync {
            syncNow()
        }
    }

    private var bluetoothUnavailable: Bool {
        return bluetooth == .off || bluetooth == .denied || bluetooth == .unsupported
    }

    // MARK: card management

    func startAddCard() {
        if let phase = addPhase {
            switch phase {
            case .noneFound, .error:
                break
            default:
                return
            }
        }
        guard runMode == nil else { return }
        startBluetooth()
        if bluetooth == .denied || bluetooth == .unsupported {
            addPhase = nil
            return
        }
        addToken += 1
        let token = addToken
        addCandidates = [:]
        addPhase = .scanning
        Task { [weak self] in
            await self?.runAddScan(token: token)
        }
    }

    func cancelAddCard() {
        addToken += 1
        let wasConnecting = addPhase == .connecting
        session.cancelScan()
        addPhase = nil
        if wasConnecting {
            Task { [weak self] in
                await self?.session.disconnect()
            }
        }
    }

    func confirmCandidate(_ candidate: Candidate) {
        guard let phase = addPhase else { return }
        switch phase {
        case .candidates:
            break
        default:
            return
        }
        addToken += 1
        let token = addToken
        session.cancelScan()
        addPhase = .connecting
        Task { [weak self] in
            await self?.runAddConnect(candidate, token: token)
        }
    }

    private func publishCandidates(token: Int) {
        guard token == addToken else { return }
        if let phase = addPhase {
            switch phase {
            case .scanning, .candidates:
                break
            default:
                return
            }
        }
        let list = addCandidates.values.sorted { $0.rssi > $1.rssi }
        addPhase = list.isEmpty ? .scanning : .candidates(list)
    }

    private func runAddScan(token: Int) async {
        session.resetForNewOperation()
        let known = Set(pairedCards.map { $0.serial })
        do {
            _ = try await session.scan(timeout: SyncController.scanSeconds) { [weak self] hit in
                guard let self = self, self.addToken == token,
                      let serial = hit.serial, !known.contains(serial) else { return false }
                self.addCandidates[serial] = Candidate(serial: serial,
                                                       name: hit.name,
                                                       peripheralUUID: hit.id,
                                                       rssi: hit.rssi)
                self.publishCandidates(token: token)
                return false
            }
        } catch {
            guard token == addToken else { return }
            log("Device search: \(error.localizedDescription)")
            if bluetoothUnavailable {
                addPhase = nil
            } else {
                addPhase = .error(error.localizedDescription)
            }
            return
        }
        guard token == addToken else { return }
        if addCandidates.isEmpty {
            addPhase = .noneFound
        } else {
            publishCandidates(token: token)
        }
    }

    private func runAddConnect(_ candidate: Candidate, token: Int) async {
        do {
            try session.select(candidate.peripheralUUID)
            try await session.connectAndOpen(attempts: 2)
            let info = try await session.deviceInfo()
            await session.disconnect()
            guard token == addToken else { return }
            let card = PairedCard(serial: candidate.serial,
                                  name: candidate.name,
                                  peripheralUUID: candidate.peripheralUUID)
            if let i = pairedCards.firstIndex(where: { $0.serial == card.serial }) {
                pairedCards[i] = card
            } else {
                pairedCards.append(card)
            }
            selectedSerial = card.serial
            cardMeta[card.serial] = CardMeta(battery: info.battery,
                                             charging: info.isCharging,
                                             firmware: info.version,
                                             lastSeen: Date())
            savePaired()
            saveMeta()
            cardMissing = false
            rows = []
            mergePendingRows()
            addPhase = nil
            log("Added device \(card.name) SN \(card.serial)")
            if autoSync { syncNow() }
        } catch {
            await session.disconnect()
            guard token == addToken else { return }
            log("Adding device failed: \(error.localizedDescription)")
            addPhase = .error(error.localizedDescription)
        }
    }

    @discardableResult
    func selectCard(_ serial: String) -> Bool {
        guard runMode == nil, addPhase == nil,
              pairedCards.contains(where: { $0.serial == serial }) else { return false }
        if selectedSerial == serial { return true }
        selectedSerial = serial
        cardMissing = false
        rows = []
        transfer = nil
        mergePendingRows()
        savePaired()
        if autoSync { syncNow() }
        return true
    }

    func canForget(_ serial: String) -> Bool {
        if runMode == .sync && serial == selectedSerial { return false }
        return addPhase == nil
    }

    @discardableResult
    func forgetCard(_ serial: String) -> Bool {
        guard canForget(serial), pairedCards.contains(where: { $0.serial == serial }) else { return false }
        pairedCards.removeAll { $0.serial == serial }
        cardMeta[serial] = nil
        if selectedSerial == serial {
            selectedSerial = pairedCards.first?.serial
            cardMissing = false
            rows = []
            transfer = nil
            mergePendingRows()
        }
        savePaired()
        saveMeta()
        log("Forgot device \(serial)")
        return true
    }

    private func savePaired() {
        if let data = try? JSONEncoder().encode(pairedCards) {
            defaults.set(data, forKey: "pairedCards")
        }
        defaults.set(selectedSerial, forKey: "selectedSerial")
    }

    private func saveMeta() {
        if let data = try? JSONEncoder().encode(cardMeta) {
            defaults.set(data, forKey: "cardMeta")
        }
    }

    private func updatePeripheralUUID(serial: String, uuid: UUID) {
        guard let i = pairedCards.firstIndex(where: { $0.serial == serial }) else { return }
        pairedCards[i].peripheralUUID = uuid
        savePaired()
        log("Updated peripheral ID for \(serial)")
    }

    private func touchLastSeen(_ serial: String) {
        var m = cardMeta[serial] ?? CardMeta()
        m.lastSeen = Date()
        cardMeta[serial] = m
        saveMeta()
    }

    // MARK: files

    private func baseDir() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("pending", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func pendingDir(serial: String) -> URL {
        let dir = baseDir().appendingPathComponent(serial, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func fileSize(_ url: URL) -> Int? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let n = attrs[.size] as? NSNumber else { return nil }
        return n.intValue
    }

    private func pendingFiles() -> [URL] {
        let fm = FileManager.default
        let top = (try? fm.contentsOfDirectory(at: baseDir(), includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        var result: [URL] = []
        for u in top {
            if u.lastPathComponent.hasSuffix(".asr") {
                result.append(u)
            } else if (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                let inner = (try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)) ?? []
                result.append(contentsOf: inner.filter { $0.lastPathComponent.hasSuffix(".asr") })
            }
        }
        return result.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func refreshPending() {
        pendingUploadCount = pendingFiles().count
    }

    private func ownerSerial(of url: URL) -> String? {
        let parent = url.deletingLastPathComponent().lastPathComponent
        return parent == "pending" ? nil : parent
    }

    private func uploadedNames(serial: String) -> Set<String> {
        return Set(defaults.stringArray(forKey: "uploadedNames.\(serial)") ?? [])
    }

    private func markUploaded(_ url: URL) {
        guard let serial = ownerSerial(of: url) else { return }
        var set = uploadedNames(serial: serial)
        set.insert(url.lastPathComponent)
        defaults.set(Array(set), forKey: "uploadedNames.\(serial)")
    }

    // MARK: rows

    private func pendingRow(_ url: URL) -> RecordingRow {
        let size = fileSize(url) ?? 0
        let name = url.lastPathComponent
        return RecordingRow(name: name,
                            date: RecordingName.date(from: name),
                            durationS: size / 4000,
                            size: size,
                            state: .pendingUpload)
    }

    private func mergePendingRows() {
        var changed = false
        for url in pendingFiles() where !rows.contains(where: { $0.name == url.lastPathComponent }) {
            rows.append(pendingRow(url))
            changed = true
        }
        if changed {
            rows.sort { $0.name > $1.name }
        }
    }

    private func setCardRows(_ files: [FileEntry]) {
        let pendingNames = Set(pendingFiles().map { $0.lastPathComponent })
        var old: [String: RecordingState] = [:]
        for r in rows {
            switch r.state {
            case .uploading, .uploaded, .pendingUpload:
                old[r.name] = r.state
            default:
                break
            }
        }
        var list: [RecordingRow] = []
        for f in files {
            let state = old[f.name] ?? (pendingNames.contains(f.name) ? RecordingState.pendingUpload : RecordingState.waiting)
            list.append(RecordingRow(name: f.name,
                                     date: RecordingName.date(from: f.name),
                                     durationS: f.durationS,
                                     size: f.size ?? f.estimatedSize,
                                     state: state))
        }
        let names = Set(files.map { $0.name })
        for url in pendingFiles() where !names.contains(url.lastPathComponent) {
            list.append(pendingRow(url))
        }
        rows = list.sorted { $0.name > $1.name }
    }

    private func updateRow(_ name: String, _ state: RecordingState) {
        if let i = rows.firstIndex(where: { $0.name == name }) {
            rows[i].state = state
        }
    }

    private func markOnServer(_ name: String) {
        if let i = rows.firstIndex(where: { $0.name == name }), rows[i].state == .waiting {
            rows[i].state = .onServer
        }
    }

    // MARK: sync entry points

    func syncNow() {
        guard runMode == nil, addPhase == nil, selectedCard != nil else { return }
        runMode = .sync
        Task { [weak self] in
            await self?.runSync(mode: .sync)
        }
    }

    func retryUploads() {
        guard runMode == nil, addPhase == nil, serverConfig != nil else { return }
        runMode = .uploadsOnly
        Task { [weak self] in
            await self?.runSync(mode: .uploadsOnly)
        }
    }

    private func runSync(mode: RunMode) async {
        UIApplication.shared.isIdleTimerDisabled = true
        log(mode == .sync ? "=== Sync ===" : "=== Uploading pending ===")
        let info = Bundle.main.infoDictionary
        let shortVersion = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        log("App version: \(shortVersion) (\(build))")
        cardMissing = false
        transfer = nil
        uploadOK = 0
        uploadFail = 0
        uploadsAborted = false

        var outcome = SyncOutcome()
        status = "Checking server…"
        let serverState = await checkServer()
        var uploader: Uploader? = nil
        if serverState.isOK, let cfg = serverConfig {
            let up = Uploader(config: cfg)
            uploader = up
            startUploads(up)
            for url in pendingFiles() {
                enqueue(url)
            }
        } else {
            log("Upload skipped: server isn't ready")
        }

        if mode == .sync, let card = selectedCard {
            outcome = await bleStage(card: card, uploader: uploader)
        }

        status = "Uploading to server"
        await finishUploads()
        refreshPending()
        transfer = nil
        UIApplication.shared.isIdleTimerDisabled = false

        var parts: [String] = []
        if mode == .sync {
            if !outcome.cardFound {
                parts.append("device not found")
            }
            if let e = outcome.bleError { parts.append("BLE error: \(e)") }
            parts.append("downloaded \(outcome.downloaded)")
            if outcome.failed > 0 { parts.append("failed \(outcome.failed)") }
        }
        parts.append("uploaded \(uploadOK)")
        if uploadFail > 0 { parts.append("upload failures \(uploadFail)") }
        if pendingUploadCount > 0 { parts.append("\(pendingUploadCount) pending") }
        switch serverStatus {
        case .unauthorized: parts.append("wrong server key")
        case .unreachable: parts.append("server unavailable")
        case .notConfigured: parts.append("no server")
        default: break
        }
        let summary = parts.joined(separator: ", ")
        log("Result: \(summary)")

        let ok = mode == .uploadsOnly
            ? (uploadFail == 0 && pendingUploadCount == 0)
            : (outcome.cardFound && !outcome.bleSkipped && outcome.bleError == nil && outcome.failed == 0
               && uploadFail == 0 && pendingUploadCount == 0)
        if mode == .sync {
            lastSync = Date()
            lastSyncOK = ok
            defaults.set(lastSync, forKey: "lastSync")
            defaults.set(ok, forKey: "lastSyncOK")
        }
        lastSyncText = summary
        status = ok ? "Done" : summary
        runMode = nil
    }

    // MARK: BLE stage

    private func bleStage(card: PairedCard, uploader: Uploader?) async -> SyncOutcome {
        var o = SyncOutcome()
        startBluetooth()
        if bluetoothUnavailable {
            o.bleSkipped = true
            o.bleError = "Bluetooth is unavailable"
            log("BLE skipped: Bluetooth is unavailable (\(bluetooth))")
            return o
        }
        session.resetForNewOperation()
        do {
            status = "Looking for device…"
            try await session.ensurePoweredOn()
            var kind = CardMatch.noMatch
            let found = try await session.scan(timeout: SyncController.scanSeconds) { hit in
                let m = CardMatcher.decide(advertSerial: hit.serial, advertID: hit.id, paired: card)
                if m.isMatch {
                    kind = m
                    return true
                }
                return false
            }
            guard let id = found else {
                o.cardFound = false
                cardMissing = true
                log("Device \(card.name) (\(card.serial)) not found")
                await session.disconnect()
                return o
            }
            if kind == .exactNewUUID {
                updatePeripheralUUID(serial: card.serial, uuid: id)
            }
            touchLastSeen(card.serial)
            try session.select(id)

            status = "Connecting…"
            try await session.connectAndOpen()

            status = "Connecting…"
            let info = try await session.deviceInfo()
            cardMeta[card.serial] = CardMeta(battery: info.battery,
                                             charging: info.isCharging,
                                             firmware: info.version,
                                             lastSeen: Date())
            saveMeta()
            log("Device \(card.name) SN \(card.serial) battery \(info.battery)% (\(info.tailText))")

            status = "Checking recordings…"
            let files = try await session.listFiles()
            log("Files on device: \(files.count)")
            try await session.selectBleChannel()

            await transferFiles(files: files, card: card, uploader: uploader, outcome: &o)
        } catch {
            o.bleError = error.localizedDescription
            if bluetoothUnavailable { o.bleSkipped = true }
            log("BLE error: \(error.localizedDescription)")
        }
        await session.disconnect()
        return o
    }

    private func transferFiles(files: [FileEntry],
                               card: PairedCard,
                               uploader: Uploader?,
                               outcome o: inout SyncOutcome) async {
        let ordered = files.sorted { $0.name < $1.name }
        let dir = pendingDir(serial: card.serial)
        let uploaded = uploadedNames(serial: card.serial)
        setCardRows(ordered)

        var neededNames: Set<String>? = nil
        if let up = uploader, !uploadsAborted {
            status = "Checking recordings…"
            do {
                let list = ordered.map { (name: $0.name, size: $0.size ?? $0.estimatedSize) }
                let missing = try await up.missing(files: list)
                neededNames = Set(missing)
                log("Server is missing \(missing.count) of \(ordered.count)")
            } catch ServerError.unauthorized {
                uploadsAborted = true
                serverStatus = .unauthorized
                log("/v1/missing: wrong server key")
            } catch {
                uploadsAborted = true
                serverStatus = .unreachable
                log("/v1/missing failed (\(error.localizedDescription)), working offline")
            }
        }

        var needed: [FileEntry] = []
        for f in ordered {
            if let names = neededNames {
                if names.contains(f.name) {
                    needed.append(f)
                } else {
                    markOnServer(f.name)
                }
            } else if uploaded.contains(f.name) {
                markOnServer(f.name)
            } else {
                needed.append(f)
            }
        }

        let count = needed.count
        for (i, f) in needed.enumerated() {
            if session.disconnected {
                log("Connection lost, stopping downloads")
                o.bleError = o.bleError ?? "The device disconnected"
                break
            }
            let dest = dir.appendingPathComponent(f.name)
            let expected = f.size
            let total = max(1, expected ?? f.estimatedSize)
            if let existing = fileSize(dest), existing == total {
                log("\(f.name) already downloaded, waiting to upload")
                updateRow(f.name, .pendingUpload)
                enqueue(dest)
                continue
            }
            status = "Downloading from device"
            updateRow(f.name, .downloading(0))
            rate.reset()
            rate.add(bytes: 0, at: Date().timeIntervalSinceReferenceDate)
            transfer = TransferProgress(fileName: f.name,
                                        receivedBytes: 0,
                                        totalBytes: total,
                                        bytesPerSecond: 0,
                                        etaSeconds: nil,
                                        fileIndex: i + 1,
                                        fileCount: count)
            var lastUI = Date.distantPast
            do {
                try await session.fetch(name: f.name, expectedSize: expected, dest: dest) { [weak self] n in
                    guard let self = self else { return }
                    let now = Date()
                    self.rate.add(bytes: n, at: now.timeIntervalSinceReferenceDate)
                    if now.timeIntervalSince(lastUI) < 0.25 { return }
                    lastUI = now
                    self.publishProgress(name: f.name, received: n, total: total, index: i + 1, count: count)
                }
                o.downloaded += 1
                updateRow(f.name, .pendingUpload)
                refreshPending()
                log("Downloaded \(f.name)")
                enqueue(dest)
            } catch {
                o.failed += 1
                updateRow(f.name, .failed(error.localizedDescription))
                log("Error on \(f.name): \(error.localizedDescription)")
                log("Stopping downloads after an error; the rest on the next sync")
                break
            }
        }
        transfer = nil
    }

    private func publishProgress(name: String, received: Int, total: Int, index: Int, count: Int) {
        transfer = TransferProgress(fileName: name,
                                    receivedBytes: received,
                                    totalBytes: total,
                                    bytesPerSecond: rate.bytesPerSecond,
                                    etaSeconds: rate.eta(remaining: total - received),
                                    fileIndex: index,
                                    fileCount: count)
        updateRow(name, .downloading(min(1, Double(received) / Double(max(1, total)))))
    }

    // MARK: upload queue

    private func startUploads(_ uploader: Uploader) {
        var cont: AsyncStream<URL>.Continuation? = nil
        let stream = AsyncStream<URL> { c in
            cont = c
        }
        uploadCont = cont
        queuedPaths = []
        uploadTask = Task { [weak self] in
            for await url in stream {
                guard let self = self else { return }
                await self.processUpload(url, uploader: uploader)
            }
        }
    }

    private func enqueue(_ url: URL) {
        guard let cont = uploadCont, !queuedPaths.contains(url.path) else { return }
        queuedPaths.insert(url.path)
        cont.yield(url)
    }

    private func finishUploads() async {
        uploadCont?.finish()
        uploadCont = nil
        if let task = uploadTask {
            await task.value
        }
        uploadTask = nil
        queuedPaths = []
    }

    private func processUpload(_ url: URL, uploader: Uploader) async {
        let name = url.lastPathComponent
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        if uploadsAborted {
            updateRow(name, .pendingUpload)
            return
        }
        let size = fileSize(url) ?? 0
        updateRow(name, .uploading)
        do {
            let result = try await uploader.upload(fileURL: url, name: name, size: size)
            switch result {
            case .stored, .exists:
                try? FileManager.default.removeItem(at: url)
                markUploaded(url)
                updateRow(name, .uploaded)
                uploadOK += 1
                log("Uploaded \(name)")
            case .conflict:
                updateRow(name, .failed("conflict (409)"))
                uploadFail += 1
                log("Conflict on \(name) (409), file stays local")
            case .unauthorized:
                uploadsAborted = true
                serverStatus = .unauthorized
                updateRow(name, .pendingUpload)
                log("Upload of \(name): wrong server key (401)")
            case .failed(let code):
                updateRow(name, .failed("HTTP \(code)"))
                uploadFail += 1
                log("Upload of \(name) returned HTTP \(code)")
            }
        } catch {
            uploadsAborted = true
            serverStatus = .unreachable
            updateRow(name, .pendingUpload)
            log("Upload of \(name) failed: \(error.localizedDescription)")
        }
        refreshPending()
    }
}
