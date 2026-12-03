import Foundation

/// User-facing strings of the pairing and update flows, in one place so they are consistent and testable.
enum Copy {
    enum Pairing {
        static let pressTitle = "Press the button on your device 5 times"
        static let pressCaption = "Press quickly, one after another."
        static let installedTitle = "Update installed"
        static let installedCaption = "Press the button on your device 5 times to reconnect."
        static let connecting = "Connecting…"
        static let successTitle = "Device paired"
        static func successCaption(_ name: String) -> String { return "\(name) is ready to sync." }
        static let timedOutTitle = "Pairing timed out"
        static let timedOutCaption = "Keep the device nearby and try again."
        static let refusedTitle = "Pairing declined"
        static let refusedCaption = "The device didn't accept pairing."
        static let pair = "Pair"
        static let tryAgain = "Try Again"
        static let cancel = "Cancel"
        static let done = "Done"
        static let close = "Close pairing"
    }

    enum Server {
        static let fullAddress = "Full address"
    }

    enum Update {
        static let available = "Update available"
        static let required = "Update required"
        static let install = "Install"
        static let later = "Later"
        static let upToDate = "Up to date"
        static let downloading = "Downloading"
        static let installing = "Installing"
        static let installEstimate = "About 1 minute"
        static let keepOpenAndNear = "Keep the app open and your phone near the device."
        static let screenStaysAwake = "Your screen will stay awake."
        static let restarting = "Restarting the device"
        static func updated(_ version: String) -> String { return "Updated to v\(version)" }
        static let failedTitle = "Update didn't finish"
        static let checking = "Checking the update"
        static let keepNearby = "Keep the device nearby."
        static let screenTitle = "Device Update"
        static let checkingDevice = "Checking the device…"
        static let keepDeviceNear = "Keep your device near your iPhone."
        static let keepPhoneNear = "Keep your iPhone near the device."
        static let reconnectsAutomatically = "Your device will reconnect automatically."
        static let pairToFinish = "Pair to finish the update"
        static let pressToReconnect = "Press the device button to reconnect."
        static let waitingForVersion = "Waiting for the device to report its version."
        static let deviceUpdated = "Device updated"
        static let readyToSync = "Ready to sync."
        static let keepAppOpen = "Keep the app open. Your screen will stay awake."
        static let installedVersion = "Installed version"
        static let installingButton = "Installing…"
        static let restartingButton = "Restarting…"
        static let checkingButton = "Checking…"
        static let tryAgain = "Try Again"
        static let mustCheckVersion = "Your installed version must be checked before retrying."
    }

    enum DeviceInfo {
        static let firmwareHeader = "Firmware"
        static let version = "Version"
        static let checkForUpdates = "Check for Updates"
        static let checking = "Checking…"
        static let upToDate = "Up to date"
        static let updateAvailable = "Update available"
        static let updateRequired = "Update required"
        static let checkFailed = "Couldn't check for updates."
        static let tryAgain = "Try again"
    }

    enum Charge {
        static let charging = "Charging"
        static let onUSB = "On USB"
        static let chargingOnUSB = "Charging · On USB"
    }

    enum Live {
        static let toggle = "Live audio"
        static let footer = "The device keeps the full recording."
    }

    enum LowBattery {
        static let toggle = "Low battery alerts"
        static let title = "Recording device battery low"
        static func body(_ level: Int) -> String { return "Your recording device is at \(level)%. Charge it soon so calls keep recording." }
        static func urgentBody(_ level: Int) -> String { return "Your recording device is at \(level)%. Charge it now so calls keep recording." }
    }

    enum Detection {
        static let row = "Detection"
        static let heartbeatDeclined = "Calls won't be detected until the device reconnects."
        static let audioTitle = "Background audio"
        static let heartbeatTitle = "Device heartbeat"
        static let ancsTitle = "Incoming-call alerts (ANCS)"
        static let audioFooter = "Most reliable; uses the most battery."
        static let heartbeatFooter = "Uses less battery but may start recording a few seconds late."
        static let ancsFooter = "Uses the least battery."
        static let needsFirmware = "Needs newer device firmware"
        static let comingLater = "Coming later"
        static let interval = "Interval"
    }

    enum Haptics {
        static let toggle = "Vibrate on record start and stop"
    }

    enum Restart {
        static let stuckTitle = "Your device isn't responding"
        static let button = "Restart device"
        static let holdButton = "Restart it by holding its button for 10 seconds."
        static let confirmTitle = "Restart your device?"
        static let confirmMessage = "A recording in progress may be lost."
        static let restarting = "Restarting…"
        static let failed = "The device didn't restart. Hold its button for 10 seconds."
        static let updateOpen = "A firmware update is still open on the device. Hold its button for 10 seconds."
    }

    enum Link {
        static let checking = "Checking device…"
        static let connecting = "Connecting…"
        static let unreachable = "Can't reach the device"
        static let retry = "Retry"
    }

    enum Calls {
        static let settingsFooter = "Uses significantly more iPhone battery."
        static let closedTitle = "Call recording is off"
        static let closedBody = "OpenCardMic was closed. Open it to keep recording calls."
    }

    enum Diagnostics {
        static let shareToggle = "Share diagnostic logs"
        static let shareFooter = "Sends log lines to your own server. Card keys and server tokens are never included."
        static let sendNow = "Send logs now"
    }

    enum Limited {
        static let title = "Pair to continue"
        static let release = "Release Device"
        static let forget = "Forget This Device"
        static let footer = "Recordings stay on the device."
    }
}
