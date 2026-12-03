import Foundation

/// Which sheet owns the screen. One precedence rule instead of several onChange handlers each hiding another view.
/// Setup is the one surface for server, device add and pairing.
enum ActiveSheet: Equatable {
    case none, setup, settings, firmware
}

struct FlowInputs: Equatable {
    var accessLimited: Bool
    var pairingRequested: Bool
    var firmwareRequested: Bool
    var firmwareRunning: Bool
    var firmwarePairing: Bool
    var settingsOpen: Bool
    /// The setup sheet is up (any entry).
    var setupOpen: Bool
}

enum FlowCoordinator {
    /// A locked device takes every sheet away except setup (pairing) and the firmware sheet that is already running or
    /// pairing. Pairing wins over a firmware sheet that is only showing its ready state; the firmware sheet embeds the
    /// pairing step itself while an install continues.
    static func resolve(_ i: FlowInputs) -> ActiveSheet {
        if i.firmwareRunning || i.firmwarePairing { return .firmware }
        if i.pairingRequested { return .setup }
        if i.accessLimited { return .none }
        if i.firmwareRequested { return .firmware }
        if i.settingsOpen { return .settings }
        if i.setupOpen { return .setup }
        return .none
    }

    /// The setup sheet must open for a pairing request: not while the firmware sheet owns it, not under Settings (a locked
    /// device closes Settings first), and not twice.
    static func setupShouldOpenForPairing(_ i: FlowInputs) -> Bool {
        guard i.pairingRequested, !i.settingsOpen, !i.setupOpen else { return false }
        return resolve(i) == .setup
    }
}
