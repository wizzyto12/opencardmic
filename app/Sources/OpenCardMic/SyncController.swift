import Foundation
import SwiftUI
import UIKit
import CoreBluetooth
import Security

private struct SyncOutcome {
    var bleSkipped = false
    var cardFound = true
    var downloaded = 0
    var failed = 0
    var deferred = 0
    var bleError: String?
    var linkHeld = false
}

@MainActor
final class SyncController: ObservableObject {
    private static let tokenAccount = "server-token"
    private static let scanSeconds = 12.0

    // MARK: published state

    @Published private(set) var serverConfig: ServerConfig? {
        didSet {
            LogRedactor.secrets = serverConfig.map { [$0.token] } ?? []
            if oldValue != serverConfig { logShipper.serverChanged() }
        }
    }
    @Published private(set) var serverStatus: ServerStatus
    @Published private(set) var setupError: String?
    @Published private(set) var cameraAccess: CameraAccess
    @Published var proposedSetup: ProposedSetup?

    @Published private(set) var autoSync: Bool {
        didSet {
            defaults.set(autoSync, forKey: "autoSync")
            updateTimer()
        }
    }
    @Published private(set) var autoPausedByStop = false

    @Published private(set) var pairedCards: [PairedCard]
    @Published private(set) var selectedSerial: String? {
        didSet {
            if oldValue != selectedSerial {
                // The lock belongs to the device that reported it: another device starts unknown (and is probed),
                // before the status and the lists are recomputed, because the status depends on the lock.
                if pairBusy { cancelPairing() }
                pairingRequests.clear()
                pairingPresented = false
                cardLock = .unknown
            }
            updateFirmwareStatus()
            scheduleListRebuild()
        }
    }
    @Published var cardMeta: [String: CardMeta]
    /// A recording the device reports right now, per serial. Cleared when the link drops.
    @Published var liveRecording: [String: LiveRecording] = [:]
    var statusTask: Task<Void, Never>?
    var statusConnectFailures = 0
    var lastStatusConnectAttempt: Date?
    var statusStorageDue = false
    var deadMan = DeadManSwitch()
    var beatSummary = BeatSummary()
    var meter = EnergyMeter()
    var lastCallCount = 0
    var runUploader: Uploader?
    var runServerChecked = false
    var networkRetry = NetworkRetryPolicy()
    var networkWatcher: NetworkWatcher?
    var deadManTask: Task<Void, Never>?
    var statusOpTask: Task<Void, Never>?
    var lastStatusRead: Date?
    @Published private(set) var releasedSerials: Set<String>
    @Published private(set) var addPhase: AddPhase?
    /// The device search has ended (candidates shown while it ran are not final until then).
    @Published private(set) var addScanSettled = false
    @Published private(set) var bluetooth: BluetoothStatus = .notStarted
    @Published private(set) var bluetoothRestricted = false
    @Published private(set) var cardMissing = false

    @Published private(set) var runMode: RunMode? {
        didSet { scheduleListRebuild() }
    }
    @Published private(set) var stopState: StopState = .none
    @Published var status = "Done"
    @Published private(set) var rows: [RecordingRow] = [] {
        didSet { scheduleListRebuild() }
    }
    @Published var listRows: [UnifiedRow] = []
    @Published var serverList = ServerListStatus()
    @Published private(set) var pendingUploadCount = 0
    @Published private(set) var lastSync: Date?
    @Published private(set) var lastSyncOK: Bool
    @Published private(set) var lastSyncText = "—"

    @Published var firmwareStatus: FirmwareStatus = .unknown
    @Published var firmwareBusy = false {
        didSet { applyIdleTimer() }
    }
    @Published var firmwareAttention = false
    @Published var firmwareChecking = false
    /// The last server check failed: Device Info says so instead of claiming "Up to date".
    @Published var firmwareCheckFailed = false
    let firmwareModel = FirmwareUpdateModel()
    let firmwareInstaller = FirmwareInstaller()
    var firmwareTask: Task<Void, Never>?
    var firmwareCheckTask: Task<Void, Never>?
    var firmwareScreenOpen = false

    let logStore = LogStore()
    let transferModel = TransferModel()

    @Published var callSettings = CallRecordingSettings()
    @Published var cleanup = CleanupSettings()
    @Published var diagnosticBusy = false
    /// Result of the last unlock step. `.unlocked` until a connection proves otherwise.
    @Published var cardLock: CardLockStatus = .unknown {
        didSet { cardLockChanged(from: oldValue) }
    }
    @Published var pairBusy = false
    /// A background check of the lock state (connect, A3, read) is running.
    @Published var probing = false
    @Published var hapticsEnabled = true
    @Published var appHapticsEnabled = true
    @Published var findActive = false
    var findTimer: Task<Void, Never>?
    var lastFirmwareVerdict: Date?
    var lastPairPresses: Int?
    var runUserInitiated = false
    var syncProgressSentAt: Date?
    var callEvaluating = false
    var heartbeatDebounce = SettingDebounce<UInt8>()
    var heartbeatDebounceTask: Task<Void, Never>?
    var heartbeatRetryTask: Task<Void, Never>?
    var telemetry = CallTelemetry()
    var heartbeatTracker = HeartbeatTracker()
    var backgroundBeats = BackgroundBeatCounter()
    var lastBeatLine: Date?
    var lastSnapshotLine: Date?
    @Published var lowBatteryAlerts = true
    @Published var liveAudioEnabled = false
    @Published private(set) var liveActive = false
    let liveStreamer = LiveStreamer()
    let wakeDiagnostics = WakeDiagnostics()
    @Published var extendWake = false
    var liveModeDeferred = false
    var batteryAlertStore = BatteryAlertStore()
    var chargeMemory = ChargeMemory()
    var lastBatterySample: Date?
    var lastWakeHandled = Date.distantPast
    /// Short text when the device stayed silent through the whole retry budget; Home offers Retry.
    @Published var linkProblem: String?
    /// A3 answers but the vendor commands don't: the card needs a restart.
    @Published var deviceStuck = false
    @Published var shareLogs = false
    @Published private(set) var cardColors = CardColorStore()
    let logShipper = LogShipper()
    var diagReadThrottle = LogThrottle(interval: 10)
    @Published var restartPhase: RestartPhase = .idle
    var restartTask: Task<Void, Never>?
    var lastE6Sent: [String: Date] = [:]
    /// The card declined the heartbeat on this connection (`b4 00 00`).
    @Published var heartbeatDeclined = false
    var showHeartbeatNotice: Bool {
        return HeartbeatNotice.visible(declined: heartbeatDeclined, method: callSettings.method, recordCalls: callSettings.enabled)
    }
    var probeTask: Task<Void, Never>?
    /// The pairing sheet, its content and what it was opened for.
    @Published var pairingPresented = false
    @Published var pairingPhase: PairingPhase = .intro
    @Published var pairingContext: PairingContext = .normal
    var pairTask: Task<Void, Never>?
    var pairToken = 0
    /// The one consent to pair, consumed once by the controller; the views never start a pairing themselves.
    var pairingRequests = PairingRequests()
    var pairAttemptCounter = 0
    var callMachine = CallRecordingMachine()
    var callTracker = CallTracker()
    var callMeta = CallMetaStore()
    var callTask: Task<Void, Never>?
    var limitTask: Task<Void, Never>?
    var callDirty = false
    var persistentTask: Task<Void, Never>?
    var persistentSeq = 0
    let callMonitor = CallMonitor()
    let silentAudio = SilentAudioKeeper()

    /// Exclusive access to the device link; see `DeviceLease`.
    let deviceLease = DeviceLease()
    var syncLease: DeviceLease.Token?
    var pairLease: DeviceLease.Token?

    var running: Bool { return runMode != nil }
    var canStop: Bool { return runMode != nil && stopState != .stopping }
    var selectedColor: CardColor? { return cardColors.effective(selectedSerial) }

    func saveCardColors() {
        if let data = try? JSONEncoder().encode(cardColors) { defaults.set(data, forKey: "card.colors") }
    }

    func cardColorSeen(serial: String, color: CardColor) {
        if cardColors.detect(serial: serial, color: color) {
            saveCardColors()
            log("Card color \(color.rawValue) for \(serial)")
        }
    }

    func setCardColorChoice(serial: String, color: CardColor?) {
        cardColors.choose(serial: serial, color: color)
        saveCardColors()
    }

    var selectedCard: PairedCard? { return pairedCards.first { $0.serial == selectedSerial } }
    var selectedMeta: CardMeta? { return selectedSerial.flatMap { cardMeta[$0] } }
    var selectedReleased: Bool { return selectedSerial.map { releasedSerials.contains($0) } ?? false }

    /// The selected device is locked and has no working key: only battery, pairing, release and forget remain.
    /// Every other path (sync, calls, cleanup, diagnostics, firmware) checks this before it sends a command.
    var accessLimited: Bool {
        return LimitedAccess.isLimited(lock: cardLock, hasCard: selectedCard != nil, released: selectedReleased)
    }

    var homeState: HomeState {
        return HomeLogic.resolveHomeState(addPhase: addPhase,
                                          bluetooth: bluetooth,
                                          selectedCard: selectedCard,
                                          selectedReleased: selectedReleased,
                                          runMode: runMode,
                                          cardMissing: cardMissing)
    }

    func markServerUnauthorized() {
        serverStatus = .unauthorized
    }

    func isReleased(_ serial: String) -> Bool { return releasedSerials.contains(serial) }

    /// True while a sync of this released device is still being torn down.
    func isReleasing(_ serial: String) -> Bool {
        return releasedSerials.contains(serial) && runMode == .sync && serial == selectedSerial
    }

    // MARK: private state

    let defaults = UserDefaults.standard
    private var timer: Timer?
    var appPhase: AppPhase = .active
    var cachedSession: CardSession?

    var control = RunControl()
    var runTask: Task<Void, Never>?
    var addTask: Task<Void, Never>?
    var addTaskSeq = 0
    var addToken = 0
    private var addCandidates: [String: Candidate] = [:]
    private var serverCheckToken = 0
    private var serverID: String?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    private var rate = TransferRate()
    private var progressThrottle = ProgressThrottle()
    private var rowIndex: [String: Int] = [:]

    let storage: StorageWorker
    var inventory = PendingInventory() {
        didSet { scheduleListRebuild() }
    }
    var deviceListings: [String: DeviceListing] = [:] {
        didSet {
            scheduleListRebuild()
            saveDeviceListings()
        }
    }
    var serverCache: ServerListCache? {
        didSet { scheduleListRebuild() }
    }
    var confirmedOnServer = Set<String>() {
        didSet { scheduleListRebuild() }
    }
    var listRebuildPending = false
    var serverListTask: Task<Void, Never>?
    var serverListLoad: ServerListLoad?
    var serverListSeq = 0
    var serverListDirty = false
    var stopPlan = StopSyncPlan()
    var stopSyncTask: Task<Void, Never>?
    var listPoll = ServerListPoll()
    var listPollTask: Task<Void, Never>?
    var serverLoadMoreFailed = false
    let recordingsStore = RecordingsCacheStore()
    private var inventoryTask: Task<Void, Never>?
    var receipts: ReceiptStore
    private var receiptSaveScheduled = false

    private var uploadCont: AsyncStream<RecordingID>.Continuation?
    private var uploadTask: Task<Void, Never>?
    private var queuedIDs = Set<RecordingID>()
    private var replacing = Set<RecordingID>()
    private var uploadsAborted = false
    private var uploadOK = 0
    private var uploadFail = 0

    var session: CardSession {
        if let s = cachedSession, !s.retired { return s }
        let s = CardSession(log: { [weak self] message in
            self?.log(message)
        }, onState: { [weak self] state in
            self?.handleBluetoothState(state)
        })
        s.onHeartbeatDeclined = { [weak self] declined in self?.heartbeatDeclined = declined }
        // Every scan that sees the card learns its color, including the add-device scan (which never goes through
        // configureDeviceFeatures) and a first pairing.
        s.onColorSeen = { [weak self] serial, color in self?.cardColorSeen(serial: serial, color: color) }
        s.onLivePacket = { [weak self] bytes in self?.liveStreamer.feed(bytes) }
        s.onLiveFrame = { [weak self] frame in self?.liveFrame(frame) }
        s.onRecordStateFrame = { [weak self] report in
            self?.liveFrame(.record(report))
            // The card's file name travels in the state push; the stream is linked to it before it ends.
            self?.liveStreamer.noteCardFilename(report.filename)
            guard report.state.isIdle else { return }
            self?.liveStreamer.finishSoon(reason: LiveEndReason.stopped)
            self?.applyDeferredLiveMode()
        }
        s.onLinkLost = { [weak self] in
            self?.heartbeatDeclined = false
            self?.liveRecording = [:]
            self?.linkLost()
        }
        s.onLockStatus = { [weak self] serial, status in
            self?.lockReported(serial: serial, status: status)
        }
        s.onHeartbeat = { [weak self] frame in
            guard let me = self else { return }
            let missed = me.heartbeatTracker.observe(frame)
            me.beatSummary.noteBeat(missed: missed, at: Date())
            me.logBeat(frame)
            if missed > 0 {
                me.log("Heartbeat: \(missed) beat(s) missed before #\(frame.seq)")
                me.readCardDiagnostics(reason: "heartbeat gap")
            }
            me.liveFrame(.heartbeat(battery: Int(frame.battery), recordState: Int(frame.recState)))
            me.deviceWoke(heartbeat: true)
        }
        s.onAnyUpdate = { [weak self] in self?.deviceWoke(heartbeat: false) }
        s.onCapabilities = { [weak self] serial, firmware, bits in
            self?.rememberCapabilities(serial, firmware: firmware, bits: bits)
        }
        s.onLockKnowledge = { [weak self] serial, k in
            self?.rememberLockKnowledge(serial, k)
        }
        s.onDeviceInfo = { [weak self] serial, info in
            self?.deviceInfoRead(serial: serial, info: info)
        }
        s.storedPeripheralID = { [weak self] in self?.selectedCard?.peripheralUUID }
        s.onRestore = { [weak self] in
            self?.refreshFeatures()
        }
        s.onDeviceStoppedRecording = { [weak self] reply in
            self?.liveFrame(.record(RecordStateReport(state: .idle, durationS: nil, filename: reply.filename)))
            self?.deviceStoppedRecording(reply)
        }
        s.onRecordingStopCompleted = { [weak self] stopped in
            self?.noteRecordingStopped(stopped)
        }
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
        self.releasedSerials = Set(d.stringArray(forKey: "releasedSerials") ?? [])

        var config: ServerConfig? = nil
        if let url = d.string(forKey: "server.url"), !url.isEmpty,
           let token = KeychainStore.read(account: SyncController.tokenAccount), !token.isEmpty {
            let name = d.string(forKey: "server.name") ?? ""
            config = ServerConfig(url: url,
                                  token: token,
                                  name: name.isEmpty ? (URLComponents(string: url)?.host ?? url) : name)
        }
        self.serverConfig = config
        LogRedactor.secrets = config.map { [$0.token] } ?? []
        self.serverStatus = config == nil ? .notConfigured : .checking
        self.cameraAccess = CameraAccess.current

        if let saved = d.object(forKey: "autoSync") as? Bool {
            self.autoSync = saved
        } else {
            self.autoSync = true
        }
        self.lastSync = d.object(forKey: "lastSync") as? Date
        self.lastSyncOK = d.bool(forKey: "lastSyncOK")

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        self.storage = StorageWorker(baseDir: docs.appendingPathComponent("pending", isDirectory: true))
        self.receipts = ReceiptStore(entries: d.stringArray(forKey: "receipts.v1") ?? [])

        // Keys became per device: the single old key moves to the selected device once.
        LockKeyMigration.migrate(store: KeychainSecrets(), selectedSerial: selectedSerial)
        for key in d.dictionaryRepresentation().keys where key.hasPrefix("firmware.checked.") { d.removeObject(forKey: key) }
        d.removeObject(forKey: "serverURL")
        d.removeObject(forKey: "cardUUID")
        migrateLegacyReceipts(config: config)
        loadRecordingsCache()

        loadFeatureSettings()
        if let data = defaults.data(forKey: "card.colors"), let store = try? JSONDecoder().decode(CardColorStore.self, from: data) { cardColors = store }
        updateFirmwareStatus()
        wakeDiagnostics.onLog = { [weak self] message in self?.log(message) }
        liveStreamer.config = { [weak self] in self?.serverConfig }
        liveStreamer.serial = { [weak self] in self?.selectedSerial }
        liveStreamer.callInfo = { [weak self] in self?.callMachine.app?.call ?? self?.callTracker.current }
        liveStreamer.onLog = { [weak self] message in self?.log(message) }
        logShipper.config = { [weak self] in self?.serverConfig }
        logShipper.entries = { [weak self] in self?.logStore.entries(forShipping: true) ?? [] }
        if logStore.persistent != nil {
            logShipper.fileChunk = { [weak self] cursor, maxBytes in await self?.logStore.chunk(after: cursor, maxBytes: maxBytes) }
            logShipper.loadCursor = { [weak self] in LogCursor.decode(self?.defaults.string(forKey: LogShipping.fileCursorKey)) }
            logShipper.saveCursor = { [weak self] c in self?.defaults.set(c.encoded, forKey: LogShipping.fileCursorKey) }
        }
        logShipper.isBackground = { [weak self] in self?.appPhase == .background }
        logShipper.send = { [weak self] text, cfg in
            self?.meter.noteRequest(.logs)
            let serials = self?.selectedSerial.map { [$0] } ?? []
            try await LogUploadTransport.send(text: text, cfg: cfg, serials: serials)
        }
        logShipper.onLog = { [weak self] message in self?.log(message) }
        shareLogs = defaults.bool(forKey: LogShipping.settingKey)
        logShipper.setEnabled(shareLogs)
        liveStreamer.onActiveChanged = { [weak self] active in self?.liveActive = active }
        callMonitor.onChange = { [weak self] in
            self?.wakeDiagnostics.noteCallEvent()
            self?.trackCalls()
            self?.evaluateCallSoon()
        }
        callMonitor.onLog = { [weak self] message in
            self?.log(message)
        }
        silentAudio.onLog = { [weak self] message in
            self?.log(message)
        }
        inventoryTask = Task { [weak self] in
            await self?.loadInventory()
        }
        if !cards.isEmpty {
            startBluetooth()
        }
        updateTimer()
        if config != nil {
            Task { [weak self] in
                await self?.checkAndFlush()
            }
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            self?.refreshFeatures()
            self?.probeLockIfNeeded()
        }
    }

    private func migrateLegacyReceipts(config: ServerConfig?) {
        let legacyKeys = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("uploadedNames.") }
        if let cfg = config {
            let server = ServerKey.normalizedURL(cfg.url)
            for key in legacyKeys {
                let serial = String(key.dropFirst("uploadedNames.".count))
                receipts.migrateLegacy(names: defaults.stringArray(forKey: key) ?? [], server: server, serial: serial)
            }
            saveReceipts()
        }
        for key in legacyKeys { defaults.removeObject(forKey: key) }
    }

    private func saveReceipts() {
        defaults.set(receipts.entries, forKey: "receipts.v1")
    }

    private func scheduleReceiptSave() {
        if receiptSaveScheduled { return }
        receiptSaveScheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            self?.receiptSaveScheduled = false
            self?.saveReceipts()
        }
    }

    // MARK: log

    func log(_ message: String) {
        logStore.append(message)
    }

    func copyLog() {
        logStore.copy()
    }

    // MARK: lifecycle

    /// The screen stays awake only while a firmware update runs in the foreground; every exit path (done, failed,
    /// cancelled, background) ends with it restored, because it follows `firmwareBusy` and the app phase.
    func applyIdleTimer() {
        let disable = IdleTimerPolicy.shouldDisable(firmwareBusy: firmwareBusy, appPhase: appPhase)
        if UIApplication.shared.isIdleTimerDisabled != disable {
            UIApplication.shared.isIdleTimerDisabled = disable
        }
    }

    func setScenePhase(_ new: AppPhase) {
        if UIFixture.active { return }
        let old = appPhase
        appPhase = new
        if old != new { log(WakeLines.scene(from: "\(old)", to: "\(new)")) }
        if new == .background, old != .background {
            backgroundBeats.enteredBackground(at: Date())
            meter.tick(at: Date(), background: false, keepAlive: silentAudio.isRunning)
            logStore.flushNow()
        }
        if new == .active, old != .active,
           let line = backgroundBeats.foreground(at: Date(), linkOpen: cachedSession?.isOpen == true) {
            log(line)
            if HeartbeatHealth.shouldReadDiagnostics(heartbeatMethod: callSettings.enabled && callSettings.method == .deviceHeartbeat,
                                                     declined: heartbeatDeclined, intervalSeconds: callSettings.heartbeatSeconds,
                                                     lastBeat: backgroundBeats.lastBeatAt, now: Date()) {
                readCardDiagnostics(reason: "foreground")
            }
        }
        applyIdleTimer()
        updateTimer()
        deadManTouch(force: true)
        if new == .active {
            if old == .background { meterTick(foregroundReturn: true) }
            startStatusLoop()
            startListPoll()
        } else if new == .background {
            stopStatusLoop()
            stopListPoll()
        }
        switch LifecyclePolicy.action(from: old, to: new) {
        case .enterBackground:
            if addPhase != nil { cancelAddCard() }
            if runMode != nil { beginBackgroundCleanup() }
        case .resume:
            wakeDiagnostics.foreground()
            recheckFirmwareOnForeground()
            sampleBatteryIfDue(foreground: true)
            refreshBluetooth()
            cameraAccess = CameraAccess.current
            autoSyncNow()
            refreshFeatures()
            probeLockIfNeeded()
            refreshServerList()
        case .none:
            break
        }
    }

    private func updateTimer() {
        timer?.invalidate()
        timer = nil
        guard autoSync else { return }
        timer = Timer.scheduledTimer(withTimeInterval: SyncSchedule.safetyNetInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.safetyNetTick()
            }
        }
    }

    func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    private func beginBackgroundCleanup() {
        if backgroundTaskID != .invalid { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "opencardmic.stop-cleanup") { [weak self] in
            Task { @MainActor in
                self?.endBackgroundCleanup()
            }
        }
    }

    private func endBackgroundCleanup() {
        if backgroundTaskID == .invalid { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }

    // MARK: automatic mode

    /// Only the user changes this from the UI; clearing the "paused by Stop" note with it.
    func setAutoSync(_ value: Bool) {
        autoPausedByStop = false
        autoSync = value
        if value { autoSyncNow() }
    }

    func autoSyncNow() {
        if UIFixture.active { return }
        guard autoSync, BackgroundSyncPolicy.mayStart(phase: appPhase, awakeForCalls: awakeForCalls),
              !BackgroundSyncPolicy.deferredByCall(callRecordingEnabled: callSettings.enabled, activeCalls: callMonitor.activeCallCount,
                                                   appRecording: callMachine.app != nil),
              !cardLock.isLocked, !pairBusy else { return }
        if HomeLogic.mayAutoSync(autoSync: autoSync, selectedReleased: selectedReleased, hasCard: selectedCard != nil)
            && !FirmwarePolicy.syncPaused(firmwareStatus) {
            syncNow()
        } else if pendingUploadCount > 0 {
            retryUploads()
        }
    }

    // MARK: server config

    /// Parses a setup link or QR payload into a proposal. Nothing is saved or uploaded until the user confirms.
    @discardableResult
    func proposeSetup(_ uri: String, source: ProposedSetup.Source) -> Bool {
        switch SetupURI.parse(uri) {
        case .success(let cfg):
            let replacing = serverConfig.flatMap { URLComponents(string: $0.url)?.host }
            proposedSetup = ProposedSetup(config: cfg, source: source, replacingHost: replacing)
            setupError = nil
            log("Setup proposed for host \(URLComponents(string: cfg.url)?.host ?? "?"); waiting for confirmation")
            return true
        case .failure(let error):
            setupError = error.localizedDescription
            log("Setup rejected: \(error.localizedDescription)")
            return false
        }
    }

    func confirmProposedSetup() {
        guard let p = proposedSetup else { return }
        // The proposal stays up when saving fails (Keychain, a sync still running), with the reason shown on it.
        if setServer(p.config) { proposedSetup = nil }
    }

    func dismissProposedSetup() {
        proposedSetup = nil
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
    private func setServer(_ cfg: ServerConfig) -> Bool {
        if running && serverConfig != nil {
            setupError = "Wait for the current sync to finish"
            return false
        }
        let st = KeychainStore.write(cfg.token, account: SyncController.tokenAccount)
        guard st == errSecSuccess else {
            setupError = "Couldn't save the key to the Keychain"
            log("Keychain write failed (\(st)); the previous server settings are unchanged")
            return false
        }
        let sameServer = serverConfig.map { ServerKey.normalizedURL($0.url) == ServerKey.normalizedURL(cfg.url) } ?? false
        resetServerList(keepCache: sameServer)
        serverConfig = cfg
        serverID = nil
        updateFirmwareStatus()
        defaults.set(cfg.url, forKey: "server.url")
        defaults.set(cfg.name, forKey: "server.name")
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
        resetServerList(keepCache: false)
        serverConfig = nil
        serverID = nil
        updateFirmwareStatus()
        serverStatus = .notConfigured
        defaults.removeObject(forKey: "server.url")
        defaults.removeObject(forKey: "server.name")
        KeychainStore.delete(account: SyncController.tokenAccount)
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
        if UIFixture.active { return }
        await inventoryTask?.value
        refreshServerList()
        guard let state = try? await checkServer() else { return }
        if state.isOK && pendingUploadCount > 0 {
            retryUploads()
        }
    }

    /// Throws only `CancellationError`. A cancelled check restores the previous status instead of leaving
    /// "Checking…" on screen.
    @discardableResult
    /// The server check and the upload worker, started once per run, when the run first needs the server.
    private func startUploaderIfServerReady() async throws -> Uploader? {
        if let up = runUploader { return up }
        if runServerChecked { return nil }
        runServerChecked = true
        status = "Checking server…"
        let serverState = try await checkServer()
        guard serverState.isOK, let cfg = serverConfig else {
            log("Upload skipped: server isn't ready")
            return nil
        }
        let up = Uploader(config: cfg)
        runUploader = up
        startUploads(up)
        for f in inventory.all { enqueue(f.id) }
        return up
    }

    private func checkServer() async throws -> ServerStatus {
        guard let cfg = serverConfig else {
            serverStatus = .notConfigured
            return .notConfigured
        }
        serverCheckToken += 1
        let token = serverCheckToken
        meter.noteRequest(.sync)
        let previous = serverStatus
        serverStatus = .checking
        let up = Uploader(config: cfg)
        var result: ServerStatus
        var newID: String?
        do {
            if try await up.ping() {
                switch try await up.health() {
                case .ok(let id):
                    result = .ok(cfg.name)
                    newID = id
                case .unauthorized: result = .unauthorized
                case .unreachable: result = .unreachable
                }
            } else {
                result = .unreachable
            }
        } catch {
            if isCancellationError(error) {
                if token == serverCheckToken, serverStatus == .checking {
                    serverStatus = previous == .checking ? .unreachable : previous
                }
                throw CancellationError()
            }
            // A real network error is a result, not an interruption: the run goes on with the server unreachable.
            result = .unreachable
            log("Server check failed: \(error.localizedDescription)")
        }
        if token == serverCheckToken && serverConfig == cfg {
            serverStatus = result
            if newID != nil { serverID = newID }
            log("Server: \(result)")
        }
        return result
    }

    func serverKeys() -> [String] {
        guard let cfg = serverConfig else { return [] }
        return ServerKey.keys(url: cfg.url, serverID: serverID)
    }

    // MARK: bluetooth

    func startBluetooth() {
        if UIFixture.active { return }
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
        if bluetooth == .ready && previous != .ready {
            refreshFeatures()
            probeLockIfNeeded()
        }
        if bluetooth == .ready && (previous == .off || previous == .denied) && !pairedCards.isEmpty {
            autoSyncNow()
        }
    }

    var bluetoothUnavailable: Bool {
        return bluetooth == .off || bluetooth == .denied || bluetooth == .unsupported
    }

    // MARK: card management

    func startAddCard() {
        if UIFixture.active { return }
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
        addScanSettled = false
        addPhase = .scanning
        // A cancelled add may still be closing its link: the new search waits for it (and its lease) instead of being ignored.
        let previous = addTask
        previous?.cancel()
        launchAddTask(after: previous) { [weak self] in
            await self?.runAddScan(token: token)
        }
    }

    /// Cancels the add. The task keeps the device lease until its link is confirmed closed, so a retry or a pairing that
    /// starts right after waits for that instead of racing it.
    func cancelAddCard() {
        addToken += 1
        addTask?.cancel()
        cachedSession?.cancelPendingWaits()
        addScanSettled = false
        addPhase = nil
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
        addScanSettled = true
        addPhase = .connecting
        let previous = addTask
        previous?.cancel()
        launchAddTask(after: previous) { [weak self] in
            await self?.runAddConnect(candidate, token: token)
        }
    }

    private func launchAddTask(after previous: Task<Void, Never>?, _ body: @escaping () async -> Void) {
        addTaskSeq += 1
        let seq = addTaskSeq
        addTask = Task { [weak self] in
            await previous?.value
            await self?.pausePersistentLoop()
            // Every add step, including its teardown, holds the device lease; a probe that has the link is asked to stop.
            var lease: DeviceLease.Token?
            if !Task.isCancelled, let me = self {
                lease = await me.deviceLease.acquire(.add, waitForSame: true, onPreempt: { [weak me] _ in me?.cancelAddCard() })
                if lease == nil {
                    me.log("Device search unavailable: the device link is in use")
                    if me.addTaskSeq == seq { me.addPhase = .error(Copy.Setup.deviceBusy) }
                }
            }
            if lease != nil, !Task.isCancelled { await body() }
            if Task.isCancelled { await self?.session.disconnect(reason: "add device cancelled") }
            self?.deviceLease.release(lease)
            if self?.addTaskSeq == seq {
                self?.addTask = nil
                self?.refreshFeatures()
                self?.servePairingRequest()
            }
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
            guard token == addToken, !isCancellationError(error) else { return }
            addScanSettled = true
            log("Device search: \(error.localizedDescription)")
            if bluetoothUnavailable {
                addPhase = nil
            } else {
                addPhase = .error(error.localizedDescription)
            }
            return
        }
        guard token == addToken else { return }
        addScanSettled = true
        if addCandidates.isEmpty {
            addPhase = .noneFound
        } else {
            publishCandidates(token: token)
        }
    }

    private func runAddConnect(_ candidate: Candidate, token: Int) async {
        do {
            session.targetSerial = candidate.serial
            try session.select(candidate.peripheralUUID)
            try await session.connectAndOpen(attempts: 2)
            let info = try await session.deviceInfo()
            let storage = try await readStorage(session, fallback: info)
            await session.disconnect()
            guard token == addToken, !Task.isCancelled else { return }
            let card = PairedCard(serial: candidate.serial,
                                  name: candidate.name,
                                  peripheralUUID: candidate.peripheralUUID)
            if let i = pairedCards.firstIndex(where: { $0.serial == card.serial }) {
                pairedCards[i] = card
            } else {
                pairedCards.append(card)
            }
            selectedSerial = card.serial
            recordMeta(serial: card.serial, info: info, storage: storage)
            savePaired()
            cardMissing = false
            rebuildRows()
            addPhase = nil
            log("Added device \(card.name) SN \(card.serial)")
            if autoSync {
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    self?.autoSyncNow()
                }
            }
        } catch {
            await session.disconnect()
            guard token == addToken, !isCancellationError(error) else { return }
            if let lock = error as? CardLockFailure, lock.status == .needsPairing {
                // A device with the lock is added like any other; it then needs its five-press pairing (limited Home
                // and the pairing sheet), because adding itself must not pair silently.
                let card = PairedCard(serial: candidate.serial, name: candidate.name, peripheralUUID: candidate.peripheralUUID)
                if let i = pairedCards.firstIndex(where: { $0.serial == card.serial }) {
                    pairedCards[i] = card
                } else {
                    pairedCards.append(card)
                }
                selectedSerial = card.serial
                savePaired()
                cardMissing = false
                rebuildRows()
                addPhase = nil
                log("Added device \(card.name) SN \(card.serial) (locked, pairing needed)")
                cardLock = .needsPairing
                return
            }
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
        transferModel.value = nil
        rebuildRows()
        savePaired()
        refreshFeatures()
        autoSyncNow()
        probeLockIfNeeded()
        return true
    }

    func canForget(_ serial: String) -> Bool {
        if firmwareBusy { return false }
        if runMode == .sync && serial == selectedSerial { return false }
        return addPhase == nil
    }

    @discardableResult
    func forgetCard(_ serial: String) -> Bool {
        guard canForget(serial), pairedCards.contains(where: { $0.serial == serial }) else { return false }
        pairedCards.removeAll { $0.serial == serial }
        KeychainCardKeyStore(serial: serial).deleteKey()
        cardMeta[serial] = nil
        cardColors.forget(serial: serial)
        saveCardColors()
        deviceListings[serial] = nil
        if releasedSerials.contains(serial) {
            releasedSerials.remove(serial)
            saveReleased()
        }
        if selectedSerial == serial {
            selectedSerial = pairedCards.first?.serial
            cardMissing = false
            transferModel.value = nil
            rebuildRows()
        }
        savePaired()
        saveMeta()
        log("Forgot device \(serial)")
        refreshFeatures()
        return true
    }

    // MARK: release / reconnect

    /// Frees the device for other apps: any sync of it is stopped through the normal Stop path (no device
    /// command, no deletion), the link is cut, and nothing connects to it again until `reconnectCard`.
    func releaseCard(_ serial: String) {
        guard !firmwareBusy, pairedCards.contains(where: { $0.serial == serial }), !releasedSerials.contains(serial) else { return }
        releasedSerials.insert(serial)
        saveReleased()
        cardMissing = false
        if pairBusy && serial == selectedSerial { cancelPairing() }
        if probing, serial == selectedSerial {
            probeTask?.cancel()
            cachedSession?.cancelPendingWaits()
        }
        linkProblem = nil
        pairingRequests.clear()
        pairingPresented = false
        log("Released device \(serial)")
        if runMode == .sync && serial == selectedSerial {
            requestStop(.release)
        }
        if addPhase != nil { cancelAddCard() }
        refreshFeatures()
    }

    func reconnectCard(_ serial: String) {
        guard releasedSerials.contains(serial) else { return }
        releasedSerials.remove(serial)
        saveReleased()
        log("Reconnected device \(serial)")
        refreshFeatures()
        guard serial == selectedSerial else { return }
        if control.running && control.stopReason == .release {
            log("The release is still being torn down; syncing continues when it has ended")
        } else {
            autoSyncNow()
        }
    }

    private func saveReleased() {
        defaults.set(Array(releasedSerials).sorted(), forKey: "releasedSerials")
    }

    private func savePaired() {
        if let data = try? JSONEncoder().encode(pairedCards) {
            defaults.set(data, forKey: "pairedCards")
        }
        defaults.set(selectedSerial, forKey: "selectedSerial")
    }

    func saveMeta() {
        if let data = try? JSONEncoder().encode(cardMeta) {
            defaults.set(data, forKey: "cardMeta")
        }
    }

    func updatePeripheralUUID(serial: String, uuid: UUID) {
        guard let i = pairedCards.firstIndex(where: { $0.serial == serial }) else { return }
        pairedCards[i].peripheralUUID = uuid
        savePaired()
        log("Updated peripheral ID for \(serial)")
    }

    /// E8 after bind; a failure other than cancellation only falls back to the storage in the 0x24 tail.
    func readStorage(_ s: CardSession, fallback info: DeviceInfo) async throws -> StorageInfo? {
        do {
            if let st = try await s.storageInfo() { return st }
        } catch {
            if isCancellationError(error) { throw error }
            log("Storage query failed: \(error.localizedDescription)")
        }
        return info.storage
    }

    /// The one place every device read lands (opcode 24 and E8): the stored record is merged first, the pending
    /// firmware install is resolved against it second, the status is derived last. See `FirmwareFlow.ingestRead`.
    func recordMeta(serial: String, info: DeviceInfo, storage: StorageInfo?) {
        let pending = pendingInstall
        let r = FirmwareFlow.ingestRead(meta: cardMeta[serial], info: info, storage: storage, now: Date(), serial: serial,
                                        pending: pending, resolve: !firmwareBusy,
                                        lock: serial == selectedSerial ? cardLock : .unlocked,
                                        release: nil, releaseServer: nil, currentServer: nil, lastCheckOK: false)
        let versionChanged = cardMeta[serial]?.firmware != r.meta.firmware
        cardMeta[serial] = r.meta
        saveMeta()
        chargeMemory.note(charging: info.isCharging, at: Date())
        feedBattery(serial: serial, level: info.battery, charging: info.isCharging, usb: info.usbOn)
        if let st = storage { log("Storage: \(Fmt.storageFreeText(st))") }
        if r.pending != pending { storePendingInstall(r.pending) }
        if serial == selectedSerial {
            firmwareModel.snapshot = FirmwareSnapshot(serial: serial, battery: info.battery,
                                                      recording: !RecordState(code: info.recState).isIdle,
                                                      wifiOn: info.wifiOn, usbOn: info.usbOn,
                                                      freeKB: storage?.freeKB ?? info.storage?.freeKB, at: Date())
            firmwareModel.readError = nil
        }
        if let o = r.outcome { applyInstallOutcome(o, version: info.version.flatMap { FirmwareVersion($0) }) }
        updateFirmwareStatus()
        guard !firmwareBusy, !callEvaluating, versionChanged else { return }
        checkFirmware(.appeared)
    }

    private func touchLastSeen(_ serial: String) {
        var m = cardMeta[serial] ?? CardMeta()
        m.lastSeen = Date()
        cardMeta[serial] = m
        saveMeta()
    }

    // MARK: files and inventory

    func pendingDir(serial: String) -> URL {
        let dir = storage.baseDir.appendingPathComponent(serial, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func loadInventory() async {
        if UIFixture.active { return }
        let scan = await storage.scan(removeStaleParts: true)
        inventory.load(scan.files.map { (id: RecordingID(cardSerial: $0.serial, name: $0.name), url: $0.url, size: $0.size) })
        if scan.ignored > 0 { log("Ignored \(scan.ignored) pending items with unexpected names") }
        publishPendingCount()
        mergePendingRows()
    }

    func publishPendingCount() {
        if pendingUploadCount != inventory.count { pendingUploadCount = inventory.count }
    }

    // MARK: rows

    private func displayName(_ name: String) -> String {
        let printable = name.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }
        var s = String(String.UnicodeScalarView(printable))
        if s.count > 40 { s = String(s.prefix(40)) + "…" }
        return s
    }

    private func pendingRow(_ f: PendingFile) -> RecordingRow {
        return RecordingRow(cardSerial: f.id.cardSerial,
                            name: f.id.name,
                            date: RecordingName.date(from: f.id.name),
                            durationS: f.size / 4000,
                            size: f.size,
                            state: .pendingUpload)
    }

    private func setRows(_ list: [RecordingRow]) {
        let sorted = list.sorted { $0.name == $1.name ? $0.cardSerial > $1.cardSerial : $0.name > $1.name }
        var idx: [String: Int] = [:]
        idx.reserveCapacity(sorted.count)
        for (i, r) in sorted.enumerated() { idx[r.id] = i }
        rowIndex = idx
        rows = sorted
    }

    private func rebuildRows() {
        setRows([])
        mergePendingRows()
    }

    private func mergePendingRows() {
        guard let serial = selectedSerial else {
            if !rows.isEmpty { setRows([]) }
            return
        }
        var list = rows
        var changed = false
        for f in inventory.all where f.id.cardSerial == serial && rowIndex[f.id.cardSerial + "/" + f.id.name] == nil {
            list.append(pendingRow(f))
            changed = true
        }
        if changed { setRows(list) }
    }

    private func setCardRows(valid: [FileEntry], invalid: [FileEntry], serial: String) {
        var old: [String: RecordingState] = [:]
        for r in rows where r.cardSerial == serial {
            switch r.state {
            case .uploading, .uploaded, .pendingUpload:
                old[r.id] = r.state
            default:
                break
            }
        }
        var list: [RecordingRow] = []
        var seen = Set<String>()
        for f in valid {
            let id = RecordingID(cardSerial: serial, name: f.name)
            let state = old[id.key] ?? (inventory.file(id) != nil ? RecordingState.pendingUpload : RecordingState.waiting)
            list.append(RecordingRow(cardSerial: serial,
                                     name: f.name,
                                     date: RecordingName.date(from: f.name),
                                     durationS: f.durationS,
                                     size: f.size ?? f.estimatedSize,
                                     state: state))
            seen.insert(id.key)
        }
        for f in invalid {
            let name = displayName(f.name)
            list.append(RecordingRow(cardSerial: serial,
                                     name: name,
                                     date: nil,
                                     durationS: f.durationS,
                                     size: f.size ?? f.estimatedSize,
                                     state: .failed("Invalid file name or size from the device")))
        }
        for f in inventory.all where f.id.cardSerial == serial && !seen.contains(f.id.key) {
            list.append(pendingRow(f))
        }
        setRows(list)
    }

    func updateRow(_ id: RecordingID, _ state: RecordingState) {
        guard let i = rowIndex[id.key], rows[i].state != state else { return }
        rows[i].state = state
    }

    private func markOnServer(_ id: RecordingID) {
        if let i = rowIndex[id.key], rows[i].state == .waiting {
            rows[i].state = .onServer
        }
    }

    private func normalizeRowsAfterStop() {
        var list = rows
        var changed = false
        for i in list.indices {
            switch list[i].state {
            case .downloading:
                list[i].state = .waiting
                changed = true
            case .uploading:
                list[i].state = .pendingUpload
                changed = true
            default:
                break
            }
        }
        if changed { rows = list }
    }

    // MARK: sync entry points

    /// The single answer to "may a sync start now": the Sync button and `syncNow` both read it.
    var canSync: Bool {
        return control.canStart && !firmwareBusy && !FirmwarePolicy.syncPaused(firmwareStatus) && addTask == nil
            && addPhase == nil && !accessLimited && !pairBusy && selectedCard != nil && !selectedReleased
            && !liveActive
    }

    func syncNow(userInitiated: Bool = false) {
        guard canSync else { return }
        startRun(.sync, userInitiated: userInitiated)
    }

    func retryUploads() {
        guard control.canStart, !firmwareBusy, addTask == nil, addPhase == nil, serverConfig != nil else { return }
        startRun(.uploadsOnly)
    }

    func startRun(_ mode: RunMode, userInitiated: Bool = false) {
        if firmwareBusy { return }
        if mode == .sync && (FirmwarePolicy.syncPaused(firmwareStatus) || accessLimited || pairBusy) { return }
        if mode == .sync {
            // A sync can be preempted by a call or a firmware update; its lease is released when the run ends.
            guard let token = deviceLease.tryAcquire(.sync, onPreempt: { [weak self] by in
                self?.requestStop(by == .firmware ? .firmware : .preemptedByCall)
            }) else {
                if deviceLease.isHeld(by: .status) {
                    yieldStatus { [weak self] in self?.startRun(mode, userInitiated: userInitiated) }
                }
                return
            }
            syncLease = token
        }
        let gen = control.begin()
        runMode = mode
        runUserInitiated = userInitiated && mode == .sync
        stopState = control.stopState
        status = "Checking server…"
        runTask = Task { [weak self] in
            await self?.runSync(mode: mode, gen: gen)
        }
    }

    /// Stop for the user: cancels the whole current run (download and upload), keeps completed files,
    /// discards only the current `.part`, and pauses Automatic so nothing restarts by itself.
    func stopSync() {
        requestStop(.user)
    }

    func requestStop(_ reason: StopReason) {
        guard control.requestStop(reason) else { return }
        stopState = control.stopState
        status = "Stopping…"
        serverCheckToken += 1
        uploadCont?.finish()
        uploadCont = nil
        runTask?.cancel()
        uploadTask?.cancel()
        cachedSession?.cancelPendingWaits()
        if CallPreemptionPolicy.pausesAutomatic(reason) && autoSync {
            autoPausedByStop = true
            autoSync = false
        }
        log("Stop requested (\(reason))")
    }

    func checkRun(_ gen: Int) throws {
        if Task.isCancelled || !control.isCurrent(gen) { throw CancellationError() }
    }

    private func runSync(mode: RunMode, gen: Int) async {
        UIApplication.shared.isIdleTimerDisabled = true
        beginBackgroundCleanup()
        log(mode == .sync ? "=== Sync ===" : "=== Uploading pending ===")
        let info = Bundle.main.infoDictionary
        let shortVersion = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        log("App version: \(shortVersion) (\(build))")
        cardMissing = false
        transferModel.value = nil
        uploadOK = 0
        uploadFail = 0
        uploadsAborted = false

        var outcome = SyncOutcome()
        runUploader = nil
        runServerChecked = false
        meter.noteSyncRun()
        await pausePersistentLoop()
        do {
            await inventoryTask?.value
            try checkRun(gen)
            if ServerContactPolicy.checkUpFront(uploadsOnly: mode == .uploadsOnly, foreground: appPhase != .background,
                                                localFilesWaiting: !inventory.all.isEmpty) {
                _ = try await startUploaderIfServerReady()
                try checkRun(gen)
            } else {
                log("Server not contacted: nothing is waiting to upload")
            }

            if mode == .sync, let card = selectedCard, !releasedSerials.contains(card.serial) {
                outcome = await bleStage(card: card, gen: gen)
            }
            try checkRun(gen)
            status = "Uploading to server"
            await finishUploads(cancel: false)
        } catch {
            log("Run interrupted")
        }
        await finishUploads(cancel: control.stopState == .stopping)

        if outcome.linkHeld, let card = selectedCard, let up = runUploader, control.isCurrent(gen) {
            await runCleanup(card: card, uploader: up, gen: gen)
        }
        if outcome.linkHeld, control.stopState != .stopping, mode == .sync,
           CardCuePolicy.syncCueWanted(downloaded: outcome.downloaded, userInitiated: runUserInitiated) {
            await cardCue(.syncFinished, recording: cardIsRecordingNow)
        }
        if outcome.linkHeld {
            let keep = persistentWanted && control.isCurrent(gen) && session.isOpen
            if !keep { await session.disconnect() }
        }

        let stopped = control.stopState == .stopping
        let reason = control.stopReason
        transferModel.value = nil
        publishPendingCount()
        UIApplication.shared.isIdleTimerDisabled = false
        endBackgroundCleanup()
        saveReceipts()

        let summary = RunSummary.make(sync: mode == .sync,
                                      stopped: stopped,
                                      cardFound: outcome.cardFound,
                                      bleSkipped: outcome.bleSkipped,
                                      bleError: outcome.bleError,
                                      downloaded: outcome.downloaded,
                                      failed: outcome.failed,
                                      uploaded: uploadOK,
                                      uploadFail: uploadFail,
                                      pending: pendingUploadCount,
                                      serverStatus: serverStatus)
        log("Result: \(summary.text)")
        logShipper.requestShip()
        if stopped {
            normalizeRowsAfterStop()
            lastSyncText = summary.text
            status = CallPreemptionPolicy.showsStopped(reason ?? .background) ? "Stopped"
                : (reason == .preemptedByCall ? "Paused for a call" : "Interrupted")
        } else {
            if mode == .sync {
                lastSync = Date()
                lastSyncOK = summary.ok
                defaults.set(lastSync, forKey: "lastSync")
                defaults.set(summary.ok, forKey: "lastSyncOK")
            }
            lastSyncText = summary.text
            status = summary.ok ? "Done" : summary.text
            if runUserInitiated { appHaptic(summary.ok ? .success : .error) }
        }
        runUserInitiated = false
        deviceLease.release(syncLease)
        syncLease = nil
        control.finish()
        stopState = control.stopState
        runMode = nil
        runTask = nil
        endBackgroundCleanup()
        if ServerContactPolicy.refreshListAfterRun(foreground: appPhase != .background, downloaded: outcome.downloaded, uploaded: uploadOK) {
            refreshServerList()
        }
        if reason == .release { autoSyncNow() }
        refreshFeatures()
        servePairingRequest()
    }

    // MARK: BLE stage

    private func bleStage(card: PairedCard, gen: Int) async -> SyncOutcome {
        var o = SyncOutcome()
        startBluetooth()
        if bluetoothUnavailable {
            o.bleSkipped = true
            o.bleError = "Bluetooth is unavailable"
            log("BLE skipped: Bluetooth is unavailable (\(bluetooth))")
            return o
        }
        let s = session
        s.targetSerial = card.serial
        s.lockKnowledge = lockKnowledge(card.serial)
        s.hapticsMask = Haptics.mask(enabled: hapticsEnabled)
        configureDeviceFeatures(s, serial: card.serial)
        let reuse = s.isOpen && s.openPeripheralID == card.peripheralUUID
        s.resetForNewOperation(keepLink: reuse)
        do {
            if reuse {
                log("Reusing the connected device")
                touchLastSeen(card.serial)
            } else {
                status = "Looking for device…"
                try await s.ensurePoweredOn()
                try checkRun(gen)
                // A scan finds nothing in the background; the saved identifier is the way to the device there.
                let knownInBackground = appPhase == .background && (try? s.selectKnown(card.peripheralUUID)) != nil
                if knownInBackground {
                    touchLastSeen(card.serial)
                } else {
                    var kind = CardMatch.noMatch
                    let found = try await s.scan(timeout: SyncController.scanSeconds) { hit in
                        let m = CardMatcher.decide(advertSerial: hit.serial, advertID: hit.id, paired: card)
                        if m.isMatch {
                            kind = m
                            return true
                        }
                        return false
                    }
                    try checkRun(gen)
                    guard let id = found else {
                        o.cardFound = false
                        cardMissing = true
                        log("Device \(card.name) (\(card.serial)) not found")
                        await s.disconnect()
                        return o
                    }
                    if kind == .exactNewUUID {
                        updatePeripheralUUID(serial: card.serial, uuid: id)
                    }
                    touchLastSeen(card.serial)
                    try s.select(id)
                }

                status = "Connecting…"
                try await s.connectAndOpen()
                try checkRun(gen)
            }

            let info = try await s.deviceInfo()
            let storage = try await readStorage(s, fallback: info)
            recordMeta(serial: card.serial, info: info, storage: storage)
            log("Device \(card.name) SN \(card.serial) battery \(info.battery)% (\(info.tailText))")

            status = "Checking recordings…"
            let files = try await s.listFiles()
            log("Files on device: \(files.count)")
            try await s.selectBleChannel()
            try checkRun(gen)

            try await transferFiles(files: files, card: card, gen: gen, outcome: &o)
        } catch {
            if !isCancellationError(error) {
                o.bleError = error.localizedDescription
                if bluetoothUnavailable { o.bleSkipped = true }
                log("BLE error: \(error.localizedDescription)")
            }
        }
        await syncProgressEnd()
        if o.bleError == nil && s.isOpen && control.isCurrent(gen) && (cleanup.enabled || persistentWanted) {
            o.linkHeld = true
        } else {
            await s.disconnect()
        }
        return o
    }

    private func transferFiles(files: [FileEntry],
                               card: PairedCard,
                               gen: Int,
                               outcome o: inout SyncOutcome) async throws {
        let serial = card.serial
        var valid: [FileEntry] = []
        var invalid: [FileEntry] = []
        for f in files.sorted(by: { $0.name < $1.name }) {
            if RecordingFilename.isValid(f.name) && SizeBounds.isValid(f.size ?? f.estimatedSize) {
                valid.append(f)
            } else {
                invalid.append(f)
            }
        }
        if !invalid.isEmpty {
            o.failed += invalid.count
            log("Rejected \(invalid.count) recordings with invalid names or sizes reported by the device")
        }
        let dir = pendingDir(serial: serial)
        setCardRows(valid: valid, invalid: invalid, serial: serial)
        recordDeviceListing(serial: serial, files: files)

        var neededNames: Set<String>? = nil
        let provenKeys = serverKeys()
        let provenCount = valid.filter { receipts.contains(servers: provenKeys, serial: serial, name: $0.name, size: $0.size ?? $0.estimatedSize) }.count
        if runUploader == nil, !uploadsAborted, serverConfig != nil,
           ServerContactPolicy.needsServer(cardFiles: valid.count, provenFiles: provenCount) {
            _ = try await startUploaderIfServerReady()
            try checkRun(gen)
        } else if runUploader == nil, !uploadsAborted, !valid.isEmpty {
            log("Server not asked: all \(valid.count) recordings on the device are already confirmed")
        }
        if let up = runUploader, !uploadsAborted {
            meter.noteRequest(.sync)
            status = "Checking recordings…"
            do {
                let list = valid.map { (name: $0.name, size: $0.size ?? $0.estimatedSize) }
                let missing = try await up.missing(files: list)
                try checkRun(gen)
                neededNames = Set(missing)
                log("Server is missing \(missing.count) of \(valid.count)")
            } catch ServerError.unauthorized {
                uploadsAborted = true
                serverStatus = .unauthorized
                log("/v1/missing: wrong server key")
            } catch {
                if isCancellationError(error) { throw CancellationError() }
                uploadsAborted = true
                serverStatus = .unreachable
                log("/v1/missing failed (\(error.localizedDescription)), working offline")
            }
        }

        let keys = serverKeys()
        var needed: [FileEntry] = []
        var unproven = 0
        for f in valid {
            let id = RecordingID(cardSerial: serial, name: f.name)
            let size = f.size ?? f.estimatedSize
            let proven = receipts.contains(servers: keys, serial: serial, name: f.name, size: size)
            if let names = neededNames {
                if names.contains(f.name) {
                    needed.append(f)
                } else if proven {
                    markOnServer(id)
                } else {
                    unproven += 1
                    needed.append(f)
                }
            } else if proven {
                markOnServer(id)
            } else {
                needed.append(f)
            }
        }
        if unproven > 0 {
            log("\(unproven) recordings match by name and size only; verifying their content before trusting them")
        }

        let count = needed.count
        for (i, f) in needed.enumerated() {
            try checkRun(gen)
            if session.disconnected {
                log("Connection lost, stopping downloads")
                o.bleError = o.bleError ?? "The device disconnected"
                break
            }
            let id = RecordingID(cardSerial: serial, name: f.name)
            let expected = f.size
            let total = max(1, expected ?? f.estimatedSize)
            if inventory.isActive(id) {
                o.deferred += 1
                log("\(f.name) is uploading now; a replacement waits for the next sync")
                continue
            }
            guard let dest = PathSafety.pendingFile(base: storage.baseDir, serial: serial, name: f.name) else {
                o.failed += 1
                updateRow(id, .failed("Invalid file name"))
                continue
            }
            if let pending = inventory.file(id), pending.size == total {
                log("\(f.name) already downloaded, waiting to upload")
                updateRow(id, .pendingUpload)
                enqueue(id)
                continue
            }
            status = "Downloading from device"
            syncProgressTick()
            updateRow(id, .downloading(0))
            rate.reset()
            rate.add(bytes: 0, at: Date().timeIntervalSinceReferenceDate)
            progressThrottle.reset()
            transferModel.value = TransferProgress(fileName: f.name,
                                                   receivedBytes: 0,
                                                   totalBytes: total,
                                                   bytesPerSecond: 0,
                                                   etaSeconds: nil,
                                                   fileIndex: i + 1,
                                                   fileCount: count)
            let part = dir.appendingPathComponent(f.name + ".part")
            do {
                let received = try await session.fetch(name: f.name, expectedSize: expected, part: part) { [weak self] n in
                    self?.syncProgressTick()
                    self?.publishProgress(id: id, received: n, total: total, index: i + 1, count: count)
                }
                if Task.isCancelled || !control.isCurrent(gen) {
                    _ = await storage.remove(part)
                    throw CancellationError()
                }
                if try await commitDownload(part: part, dest: dest, id: id, size: received) {
                    o.downloaded += 1
                    updateRow(id, .pendingUpload)
                    publishPendingCount()
                    log("Downloaded \(f.name)")
                    enqueue(id)
                } else {
                    o.deferred += 1
                    log("\(f.name) started uploading during the download; the new copy was discarded")
                    updateRow(id, .pendingUpload)
                }
            } catch {
                if isCancellationError(error) || !control.isCurrent(gen) {
                    _ = await storage.remove(part)
                    throw CancellationError()
                }
                o.failed += 1
                updateRow(id, .failed(error.localizedDescription))
                log("Error on \(f.name): \(error.localizedDescription)")
                log("Stopping downloads after an error; the rest on the next sync")
                break
            }
        }
        transferModel.value = nil
    }

    /// Moves a completed `.part` over the pending file unless that recording's upload has begun. Reserved
    /// first, so an upload cannot start between the check and the move.
    private func commitDownload(part: URL, dest: URL, id: RecordingID, size: Int) async throws -> Bool {
        if inventory.isActive(id) {
            _ = await storage.remove(part)
            return false
        }
        replacing.insert(id)
        defer { replacing.remove(id) }
        if let err = await storage.replace(dest, with: part) { throw err }
        inventory.commit(id: id, url: dest, size: size)
        return true
    }

    /// Download progress goes to the small `transferModel` only (at most 10 times a second). The recordings list and the
    /// published `rows` are not touched: the row shows the live percentage from the model.
    private func publishProgress(id: RecordingID, received: Int, total: Int, index: Int, count: Int) {
        let now = Date()
        rate.add(bytes: received, at: now.timeIntervalSinceReferenceDate)
        guard progressThrottle.allow(at: now, final: received >= total) else { return }
        transferModel.value = TransferProgress(fileName: id.name,
                                               receivedBytes: received,
                                               totalBytes: total,
                                               bytesPerSecond: rate.bytesPerSecond,
                                               etaSeconds: rate.eta(remaining: total - received),
                                               fileIndex: index,
                                               fileCount: count)
    }

    // MARK: upload queue

    private func startUploads(_ uploader: Uploader) {
        var cont: AsyncStream<RecordingID>.Continuation? = nil
        let stream = AsyncStream<RecordingID> { c in
            cont = c
        }
        uploadCont = cont
        queuedIDs = []
        uploadTask = Task { [weak self] in
            for await id in stream {
                if Task.isCancelled { break }
                guard let self = self else { return }
                await self.processUpload(id, uploader: uploader)
            }
        }
    }

    func enqueue(_ id: RecordingID) {
        guard let cont = uploadCont, !queuedIDs.contains(id) else { return }
        queuedIDs.insert(id)
        cont.yield(id)
    }

    private func finishUploads(cancel: Bool) async {
        uploadCont?.finish()
        uploadCont = nil
        if cancel { uploadTask?.cancel() }
        if let task = uploadTask {
            await task.value
        }
        uploadTask = nil
        queuedIDs = []
    }

    private func processUpload(_ id: RecordingID, uploader: Uploader) async {
        queuedIDs.remove(id)
        if uploadsAborted {
            updateRow(id, .pendingUpload)
            return
        }
        guard !replacing.contains(id), let job = inventory.begin(id) else { return }
        updateRow(id, .uploading)
        guard let sha = await storage.sha256(of: job.url) else {
            inventory.abandon(job)
            updateRow(id, .failed("Couldn't read the file"))
            uploadFail += 1
            log("Couldn't hash \(id.name); the file stays on this phone")
            return
        }
        meter.noteRequest(.upload)
        do {
            let result = try await uploader.upload(fileURL: job.url, name: id.name, size: job.size, sha256: sha,
                                                   call: callMeta.info(for: id.key))
            switch result {
            case .stored, .exists:
                if callMeta.info(for: id.key) != nil {
                    callMeta.remove(key: id.key)
                    saveCallMeta()
                }
                receipts.add(server: serverKeys().first ?? "", serial: id.cardSerial, name: id.name, size: job.size, sha256: sha)
                scheduleReceiptSave()
                confirmedOnServer.insert(id.key)
                if listPoll.allowsRefreshAfterUpload(at: Date()) { refreshServerList() }
                if inventory.complete(job) {
                    if let err = await storage.remove(job.url) {
                        inventory.commit(id: id, url: job.url, size: job.size)
                        log("Couldn't delete the uploaded file \(id.name): \(err.localizedDescription)")
                    }
                } else {
                    log("\(id.name) was uploaded, but a newer copy is pending and was kept")
                }
                updateRow(id, .uploaded)
                uploadOK += 1
                log("Uploaded \(id.name)")
            case .unauthorized:
                inventory.abandon(job)
                uploadsAborted = true
                serverStatus = .unauthorized
                updateRow(id, .pendingUpload)
                log("Upload of \(id.name): wrong server key (401)")
            default:
                inventory.abandon(job)
                let message = ResponseValidator.message(for: result) ?? "Upload failed"
                if result == .forbidden { uploadsAborted = true }
                updateRow(id, .failed(message))
                uploadFail += 1
                log("Upload of \(id.name): \(message); the file stays on this phone")
            }
        } catch {
            inventory.abandon(job)
            updateRow(id, .pendingUpload)
            if !isCancellationError(error) {
                uploadsAborted = true
                serverStatus = .unreachable
                log("Upload of \(id.name) failed: \(error.localizedDescription)")
            }
        }
        publishPendingCount()
    }
}

#if DEBUG
/// UI fixture mode (screenshot run): writes static state into the controller. Not compiled into Release.
extension SyncController {
    func apply(fixture s: UIFixtureSnapshot) {
        serverConfig = s.server
        serverStatus = s.serverStatus
        cameraAccess = s.cameraAccess
        pairedCards = s.cards
        selectedSerial = s.cards.first?.serial
        cardMeta = s.meta
        bluetooth = s.bluetooth
        cardLock = s.lock
        runMode = s.runMode
        addPhase = s.addPhase
        addScanSettled = s.addPhase != nil && s.addPhase != .scanning
        proposedSetup = s.proposal
        pairingPresented = s.pairingPresented
        pairingPhase = s.pairingPhase
        pendingUploadCount = s.pendingUploads
        lastSync = s.lastSync
        lastSyncOK = s.lastSyncOK
        status = s.status
        transferModel.value = s.transfer
        listRows = s.rows
        firmwareStatus = s.firmware
        firmwareModel.state = s.firmwareState
        firmwareModel.snapshot = s.firmwareSnapshot
        for line in s.logLines { logStore.append(line) }
    }
}
#endif
