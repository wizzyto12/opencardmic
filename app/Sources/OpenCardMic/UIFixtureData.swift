import Foundation

#if DEBUG
/// Everything a fixture writes into the controller. Applied once by `SyncController.apply(fixture:)` before the first frame.
struct UIFixtureSnapshot {
    var cards: [PairedCard] = []
    var meta: [String: CardMeta] = [:]
    var server: ServerConfig?
    var serverStatus: ServerStatus = .notConfigured
    var bluetooth: BluetoothStatus = .ready
    var cameraAccess: CameraAccess = .unavailable
    var lock: CardLockStatus = .unlocked
    var runMode: RunMode?
    var addPhase: AddPhase?
    var proposal: ProposedSetup?
    var pairingPresented = false
    var pairingPhase: PairingPhase = .intro
    var pendingUploads = 0
    var lastSync: Date?
    var lastSyncOK = true
    var status = "Done"
    var transfer: TransferProgress?
    var rows: [UnifiedRow] = []
    var firmware: FirmwareStatus = .unknown
    var firmwareState: FirmwareUiState = .ready
    var firmwareSnapshot: FirmwareSnapshot?
    var logLines: [String] = []
}

enum UIFixtureData {
    static let serial = UIFixture.deviceSerial
    static let peripheral = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    static let card = PairedCard(serial: serial, name: "OpenCard", peripheralUUID: peripheral)
    static let serverConfig = ServerConfig(url: "https://rec.example.com", token: "fixture-token", name: "rec.example.com")

    private static func release(_ version: String) -> FirmwareRelease {
        return FirmwareRelease(id: "fixture-release", model: "opencard", version: FirmwareVersion(version)!,
                               minSupported: FirmwareVersion("19.0.0")!,
                               parts: [FirmwarePart(target: .main, size: 1_400_000, sha256: "", md5: "")])
    }

    private static func meta(battery: Int = 82, charging: Bool = false, usb: Bool = false) -> [String: CardMeta] {
        var m = CardMeta()
        m.battery = battery
        m.charging = charging
        m.usb = usb
        m.batteryAt = Date()
        m.firmware = "19.29.26"
        m.lastSeen = Date()
        m.storage = StorageSnapshot(info: StorageInfo(usedKB: 3_200_000, totalKB: 7_500_000)!, at: Date())
        m.lockCapable = true
        return [serial: m]
    }

    private static func row(_ name: String, minutesAgo: Int, seconds: Int, device: Bool = false, phone: Bool = false,
                            server: Bool = false, transfer: Transfer = .none, failure: String? = nil) -> UnifiedRow {
        return UnifiedRow(id: "\(serial)/\(name)", name: name, date: Date().addingTimeInterval(TimeInterval(-minutesAgo * 60)),
                          durationS: seconds, size: seconds * 16_000, onDevice: device, onPhone: phone, onServer: server,
                          serverID: server ? "srv-\(name)" : nil, transfer: transfer, failure: failure, playable: phone || server,
                          fromSelectedDevice: true)
    }

    private static var uploaded: [UnifiedRow] {
        return [row("20261203_093000", minutesAgo: 95, seconds: 1260, phone: true, server: true),
                row("20261203_081500", minutesAgo: 170, seconds: 340, server: true),
                row("20261202_171000", minutesAgo: 1020, seconds: 2710, server: true),
                row("20261202_120500", minutesAgo: 1290, seconds: 95, server: true)]
    }

    private static func base() -> UIFixtureSnapshot {
        var s = UIFixtureSnapshot()
        s.cards = [card]
        s.meta = meta()
        s.server = serverConfig
        s.serverStatus = .ok("rec.example.com")
        s.lastSync = Date().addingTimeInterval(-300)
        s.rows = uploaded
        s.firmware = .upToDate
        return s
    }

    static func snapshot(for name: UIFixtureName) -> UIFixtureSnapshot {
        var s = base()
        switch name {
        case .homeIdle:
            break
        case .homeSyncing:
            s.runMode = .sync
            s.status = "Downloading 2 of 5"
            s.transfer = TransferProgress(fileName: "20261203_101500", receivedBytes: 14_000_000, totalBytes: 38_000_000,
                                          bytesPerSecond: 1_200_000, etaSeconds: 20, fileIndex: 2, fileCount: 5)
            s.pendingUploads = 1
            s.rows = [row("20261203_101500", minutesAgo: 12, seconds: 2400, device: true, transfer: .downloading(0.37))]
                + [row("20261203_100000", minutesAgo: 30, seconds: 610, phone: true, transfer: .queuedUpload)] + uploaded
        case .homeCharging:
            s.meta = meta(battery: 64, charging: true, usb: true)
        case .homeLocked:
            s.lock = .needsPairing
            s.rows = []
        case .homeOffline:
            s.serverStatus = .unreachable
            s.pendingUploads = 3
            s.rows = [row("20261203_101500", minutesAgo: 12, seconds: 2400, phone: true, transfer: .queuedUpload),
                      row("20261203_100000", minutesAgo: 30, seconds: 610, phone: true, transfer: .queuedUpload),
                      row("20261203_093000", minutesAgo: 95, seconds: 1260, phone: true, transfer: .queuedUpload)] + Array(uploaded.dropFirst())
        case .homeUpdate:
            s.firmware = .available(release("19.30.1"))
        case .setupChoose, .setupScan, .setupManual:
            s.server = nil
            s.serverStatus = .notConfigured
            s.cards = []
            s.meta = [:]
            s.rows = []
        case .setupConnected:
            s.cards = []
            s.meta = [:]
            s.rows = []
        case .setupConfirm:
            s.server = nil
            s.serverStatus = .notConfigured
            s.cards = []
            s.meta = [:]
            s.rows = []
            s.proposal = ProposedSetup(config: serverConfig, source: .qr, replacingHost: nil)
        case .setupLooking, .setupNone, .setupFound, .setupConnecting:
            s.cards = []
            s.meta = [:]
            s.rows = []
            switch name {
            case .setupLooking: s.addPhase = .scanning
            case .setupNone: s.addPhase = .noneFound
            case .setupConnecting: s.addPhase = .connecting
            default: s.addPhase = .candidates([Candidate(serial: serial, name: "OpenCard", peripheralUUID: peripheral, rssi: -52)])
            }
        case .setupPairing, .setupConnectingActivity, .setupProvisioning, .setupAuthenticating, .setupPaired, .setupTimeout,
             .setupRefused:
            s.lock = .needsPairing
            s.pairingPresented = true
            switch name {
            case .setupConnectingActivity: s.pairingPhase = .waiting(presses: nil)
            case .setupProvisioning, .setupAuthenticating: s.pairingPhase = .authenticating
            case .setupPaired: s.pairingPhase = .success
            case .setupTimeout: s.pairingPhase = .timedOut
            case .setupRefused: s.pairingPhase = .refused
            default: s.pairingPhase = .waiting(presses: 2)
            }
        case .setupDone:
            break
        case .updateReady, .updateInstalling, .updateDone, .updateDownloading, .updateRestarting, .updatePairing,
             .updateVerifying, .updateFailed, .updateBlocked:
            s.firmware = .available(release("19.30.1"))
            s.firmwareSnapshot = FirmwareSnapshot(serial: serial, battery: name == .updateBlocked ? 4 : 82, recording: false,
                                                  wifiOn: false, usbOn: false, freeKB: 4_300_000, at: Date())
            switch name {
            case .updateDownloading:
                s.firmwareState = .running(FirmwareProgress(phase: .downloading, fraction: 0.07, cancelable: true))
            case .updateInstalling:
                s.firmwareState = .running(FirmwareProgress(phase: .installing, fraction: 0.42, cancelable: false))
            case .updateRestarting:
                s.firmwareState = .running(FirmwareProgress(phase: .restarting, fraction: 1, cancelable: false))
            case .updatePairing:
                s.lock = .needsPairing
                s.firmwareState = .pairing
                s.pairingPhase = .waiting(presses: 2)
            case .updateVerifying:
                s.firmwareState = .verifying
            case .updateFailed:
                s.firmwareState = .failed("")
            case .updateDone:
                s.firmwareState = .done("19.30.1")
            default:
                break
            }
        case .settings, .settingsDeviceInfo, .settingsServer, .settingsDetection:
            break
        case .logs:
            s.logLines = ["Scan started", "Found OpenCard A1B2C3D4 (rssi -52)", "Link open", "Heartbeat #12 battery 82%",
                          "Listing recordings: 5 on device", "Download 20261203_101500: 14.0 of 38.0 MB",
                          "Upload 20261203_093000 ok", "Sync finished: 5 downloaded, 5 uploaded"]
        }
        return s
    }
}
#endif
