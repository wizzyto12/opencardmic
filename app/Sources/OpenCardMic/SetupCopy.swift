import Foundation

/// The setup sheet's strings and the per-state content of its device stages, exactly as in the approved board. One pure
/// function decides what the persistent device view shows, so the same art and marks stay mounted from search to result.
extension Copy {
    enum Setup {
        static let navFull = "Set Up OpenCardMic"
        static let navServer = "Connect Server"
        static let navAdd = "Add Device"
        static let navPair = "Pair Device"
        static let back = "Back"
        static let cancel = "Cancel"

        static let chooseTitle = "Connect Server"
        static let scanQR = "Scan QR Code"
        static let enterManually = "Enter Manually"
        static let scanTitle = "Scan your server's code."
        static let scanCaption = "Point the camera at the QR code."
        static let cameraUnavailable = "Camera preview unavailable"
        static let cameraDenied = "Camera access is off. Enter the server manually, or allow Camera in iPhone Settings."
        static let allowCamera = "Allow in Settings"
        static let manualTitle = "Server address"
        static let address = "Address"
        static let accessKey = "Access key"
        static let continueTitle = "Continue"
        static let confirmTitle = "Upload recordings here?"
        static let fullAddress = "Full address"
        static let confirmCaption = "Only connect to a server you set up yourself."
        static func replaces(_ host: String) -> String { return "This replaces your current server (\(host))." }
        static let connect = "Connect"
        static let serverDoneTitle = "Server connected"
        static let serverDoneCaption = "Ready to upload recordings."
        static let done = "Done"
        static let firstSync = "Syncing…"
        static let deviceBusy = "The device is busy. Try again in a moment."
    }
}

enum SetupDeviceAction: Equatable {
    case connect, done, searchAgain, tryAgain

    var title: String {
        switch self {
        case .connect: return Copy.Setup.connect
        case .done: return Copy.Setup.done
        case .searchAgain: return "Search Again"
        case .tryAgain: return "Try Again"
        }
    }
}

/// What the persistent device view shows in one state. `name == nil` means the device is not known yet.
struct SetupDeviceModel: Equatable {
    var name: String?
    var title: String
    var caption: String
    var status: String
    var action: SetupDeviceAction?
    /// Marks filled from device reports (0 until pairing starts).
    var presses: Int
    /// Authenticated success: green sweep and the check.
    var succeeded: Bool
    /// The Cancel control is hidden once the outcome is a success.
    var canCancel: Bool
    /// Something is happening that the user waits for: the one activity indicator of the sheet is shown.
    var activity: Bool = false
}

enum SetupDeviceCopy {
    /// `scanSettled`: the device search has ended, so "Device found" is final. `syncing`: the first sync runs while the
    /// result is open; the success mark stays and the status line says so.
    static func model(stage: SetupStage, pairing: PairingPhase, deviceName: String, scanSettled: Bool = true,
                      syncing: Bool = false) -> SetupDeviceModel? {
        func m(_ name: String?, _ title: String, _ caption: String, _ status: String, _ action: SetupDeviceAction? = nil,
               presses: Int = 0, succeeded: Bool = false, activity: Bool = false) -> SetupDeviceModel {
            let working = activity || (succeeded && syncing)
            return SetupDeviceModel(name: name, title: title, caption: caption,
                                    status: succeeded && syncing ? Copy.Setup.firstSync : status, action: action,
                                    presses: presses, succeeded: succeeded, canCancel: !succeeded, activity: working)
        }
        switch stage {
        case .searching:
            return m("Looking for devices…", "Keep your device nearby.", "", "Searching nearby", activity: true)
        case .noneFound:
            return m("No device found", "Nothing found nearby.", "Keep it nearby and make sure it is on.", "No device found", .searchAgain)
        case .found:
            return m(deviceName, "Ready to connect.", "Connecting also starts pairing.",
                     scanSettled ? "Device found" : "Searching nearby", .connect, activity: !scanSettled)
        case .connectingDevice:
            return m(deviceName, "Connecting…", "Keep your device nearby.", "Opening a secure connection", activity: true)
        case .deviceError(let message):
            return m(deviceName, "Couldn’t connect.", message, "No success was reported", .tryAgain)
        case .deviceDone:
            return m(deviceName, "Device added.", "", "Ready to sync.", .done, presses: PairingFlow.requiredPresses, succeeded: true)
        case .pairing:
            switch pairing {
            case .intro, .waiting(presses: nil):
                return m(deviceName, "Connecting…", "Keep your device nearby.", "Opening a secure connection", activity: true)
            case .waiting(let n):
                let count = PairingFlow.clamp(n ?? 0)
                return m(deviceName, "Press the device button 5 times.", "Press quickly, one after another.",
                         "\(count) of \(PairingFlow.requiredPresses) presses", presses: count, activity: true)
            case .authenticating:
                return m(deviceName, "Connecting…", "All five presses received.", "Waiting for device confirmation",
                         presses: PairingFlow.requiredPresses, activity: true)
            case .success:
                return m(deviceName, "Device paired.", "", "Ready to sync.", .done, presses: PairingFlow.requiredPresses, succeeded: true)
            case .timedOut:
                return m(deviceName, "Pairing timed out.", "Keep the device nearby and try again.", "No success was reported", .tryAgain)
            case .refused:
                return m(deviceName, "Pairing declined.", "The device didn’t accept pairing.", "No success was reported", .tryAgain)
            case .busy:
                return m(deviceName, "Couldn’t start pairing.", "The device is busy. Try again in a moment.", "No success was reported", .tryAgain)
            }
        default:
            return nil
        }
    }

    /// The navigation bar's title for an entry and stage.
    static func navTitle(entry: SetupEntry, stage: SetupStage) -> String {
        switch entry {
        case .full: return Copy.Setup.navFull
        case .pairAgain: return Copy.Setup.navPair
        case .addDevice: return Copy.Setup.navAdd
        case .serverOnly: return Copy.Setup.navServer
        }
    }

    /// Back is offered inside the server steps, never at the start or on a result.
    static func showsBack(stage: SetupStage) -> Bool {
        switch stage {
        case .scanServer, .manualServer, .confirmServer: return true
        default: return false
        }
    }
}

/// The sheet's height: at least the board's 490 pt shell, otherwise what its content needs.
enum SetupSheetHeight {
    static let minimum: CGFloat = 490
    static func detent(measured: CGFloat) -> CGFloat {
        return max(minimum, measured >= 100 ? measured : minimum)
    }

    /// The same rule with the native bottom inset added once on top of the minimum shell.
    static func detent(measured: CGFloat, bottomInset: CGFloat) -> CGFloat {
        return max(minimum + bottomInset, measured >= 100 ? measured : 0)
    }
}
