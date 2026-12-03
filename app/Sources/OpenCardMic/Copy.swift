import Foundation

/// User-facing strings of the pairing and update flows, in one place so they are consistent and testable.
enum Copy {
    enum Pairing {
        static let introCaption = "Pair this device with your iPhone."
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
        static func stillOn(_ version: String) -> String { return "Your device is still on v\(version)." }
        static let checking = "Checking the update"
        static let keepNearby = "Keep the device nearby."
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
        static let footer = "Streams recordings live to your server while they record. The device still keeps the full recording."
    }

    enum LowBattery {
        static let toggle = "Low battery alerts"
        static let footer = "Notifies you when the recording device is almost empty."
        static let title = "Recording device battery low"
        static func body(_ level: Int) -> String { return "Your recording device is at \(level)%. Charge it soon so calls keep recording." }
        static func urgentBody(_ level: Int) -> String { return "Your recording device is at \(level)%. Charge it now so calls keep recording." }
    }

    enum Detection {
        static let row = "Detection"
        static let heartbeatDeclined = "Device heartbeat unavailable. Calls won't be detected until the device reconnects."
        static let audioTitle = "Background audio"
        static let heartbeatTitle = "Device heartbeat"
        static let ancsTitle = "Incoming-call alerts (ANCS)"
        static let audioFooter = "Most reliable, uses the most battery."
        static let heartbeatFooter = "Uses less battery, a call may start recording a few seconds late."
        static let ancsFooter = "Uses the least battery."
        static let needsFirmware = "Needs newer device firmware"
        static let comingLater = "Coming later"
        static let interval = "Interval"
    }

    enum Haptics {
        static let toggle = "Vibrate on record start and stop"
        static let footer = "The device vibrates when recording starts or stops from the app."
    }

    enum Restart {
        static let stuckTitle = "Your device isn't responding"
        static let button = "Restart device"
        static let holdButton = "Restart it by holding its button for 10 seconds."
        static let confirmTitle = "Restart your device?"
        static let confirmMessage = "A recording in progress may be lost. The device reconnects by itself in a moment."
        static let restarting = "Restarting…"
        static let failed = "The device didn't restart. Hold its button for 10 seconds."
        static let updateOpen = "A firmware update is still open on the device. Hold its button for 10 seconds."
        static let rowFooter = "Restarts the device if it stops responding."
    }

    enum Link {
        static let checking = "Checking device…"
        static let connecting = "Connecting…"
        static let unreachable = "Can't reach the device"
        static let retry = "Retry"
    }

    enum Calls {
        static let settingsFooter = "Starts and stops recording for calls from any app. Uses noticeably more battery."
        static let closedTitle = "Call recording is off"
        static let closedBody = "OpenCardMic was closed. Open it to keep recording calls."
    }

    enum Limited {
        static let title = "Pair to continue"
        static let body = "Connect this iPhone to your device."
        static let release = "Release Device"
        static let forget = "Forget This Device"
        static let footer = "Release disconnects the device. Recordings stay on it."
    }
}
