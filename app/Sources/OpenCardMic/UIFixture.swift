import Foundation

/// Names of the static screens the screenshot run renders (`-UIFixture <name>` on the launch arguments).
/// The enum itself is harmless in every configuration; only a DEBUG build ever reads the launch argument, so a shipped
/// (Release) app cannot enter fixture mode and `active` is a constant false there.
enum UIFixtureName: String, CaseIterable {
    case homeSyncing = "home-syncing"
    case homeIdle = "home-idle"
    case homeCharging = "home-charging"
    case homeLocked = "home-locked"
    case homeOffline = "home-offline"
    case homeUpdate = "home-update"
    case setupChoose = "setup-choose"
    case setupScan = "setup-scan"
    case setupManual = "setup-manual"
    case setupConfirm = "setup-confirm"
    case setupConnected = "setup-connected"
    case setupLooking = "setup-looking"
    case setupNone = "setup-none"
    case setupFound = "setup-found"
    case setupConnecting = "setup-connecting"
    case setupPairing = "setup-pairing-2of5"
    case setupConnectingActivity = "setup-connecting-activity"
    case setupProvisioning = "setup-provisioning"
    case setupAuthenticating = "setup-authenticating"
    case setupPaired = "setup-paired"
    case setupTimeout = "setup-timeout"
    case setupRefused = "setup-refused"
    case setupDone = "setup-done"
    case updateReady = "update-ready"
    case updateInstalling = "update-installing"
    case updateDone = "update-done"
    case updateDownloading = "update-downloading"
    case updateRestarting = "update-restarting"
    case updatePairing = "update-pairing"
    case updateVerifying = "update-verifying"
    case updateFailed = "update-failed"
    case updateBlocked = "update-blocked"
    case settings = "settings"
    case settingsDeviceInfo = "settings-device-info"
    case logs = "logs"
    case settingsServer = "settings-server"
    case settingsDetection = "settings-detection"
}

/// What ContentView opens on top of Home when a fixture starts.
enum UIFixturePresentation: Equatable {
    case home
    case setup(SetupEntry)
    case firmware
    case settings
}

enum UIFixture {
    /// Launch argument key: `-UIFixture home-idle`.
    static let argumentKey = "UIFixture"

    /// Serial of the fixture device (also used outside DEBUG-only data so route code compiles everywhere).
    static let deviceSerial = "A1B2C3D4"

    static var current: UIFixtureName? {
        #if DEBUG
        guard let raw = UserDefaults.standard.string(forKey: argumentKey) else { return nil }
        return UIFixtureName(rawValue: raw)
        #else
        return nil
        #endif
    }

    /// True only in a DEBUG build launched with a known fixture. While true the controller does no Bluetooth, no network
    /// and no background refresh, so the fixture state stays exactly as written.
    static var active: Bool { return current != nil }

    static var presentation: UIFixturePresentation {
        switch current {
        case .setupChoose, .setupScan, .setupManual, .setupConnected: return .setup(.serverOnly)
        case .setupConfirm: return .setup(.full)
        case .setupLooking, .setupNone, .setupFound, .setupConnecting, .setupDone: return .setup(.addDevice)
        case .setupPairing, .setupConnectingActivity, .setupProvisioning, .setupAuthenticating, .setupPaired, .setupTimeout,
             .setupRefused: return .setup(.full)
        case .updateReady, .updateInstalling, .updateDone, .updateDownloading, .updateRestarting, .updatePairing,
             .updateVerifying, .updateFailed, .updateBlocked: return .firmware
        case .settings, .settingsDeviceInfo, .logs, .settingsServer, .settingsDetection: return .settings
        default: return .home
        }
    }

    /// Setup sheet: the server step the fixture starts on.
    static var setupRoute: SetupRoute {
        switch current {
        case .setupScan: return .scan
        case .setupManual: return .manual
        default: return .choose
        }
    }

    /// Setup sheet: a server was just confirmed (the "Server connected" result).
    static var setupServerJustConnected: Bool { return current == .setupConnected }

    /// Setup sheet: the device was just added (the result step).
    static var setupDeviceJustAdded: Bool { return current == .setupDone }

    /// Settings: the screen pushed on top of the list.
    static var settingsPath: [SettingsRoute] {
        switch current {
        case .settingsDeviceInfo: return [.device(deviceSerial)]
        case .logs: return [.logs]
        case .settingsServer: return [.server]
        case .settingsDetection: return [.detection]
        default: return []
        }
    }
}
