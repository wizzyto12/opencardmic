import Foundation

/// Which sheet owns the screen. One precedence rule instead of several onChange handlers each hiding another view.
enum ActiveSheet: Equatable {
    case none, setup, settings, addDevice, pairing, firmware
}

struct FlowInputs: Equatable {
    var accessLimited: Bool
    var pairingRequested: Bool
    var firmwareRequested: Bool
    var firmwareRunning: Bool
    var firmwarePairing: Bool
    var settingsOpen: Bool
    var setupOpen: Bool
    var addOpen: Bool
}

enum FlowCoordinator {
    /// A locked device takes every sheet away except pairing and the firmware sheet that is already running or pairing.
    /// Pairing wins over a firmware sheet that is only showing its ready state; the firmware sheet embeds the pairing
    /// step itself while an install continues.
    static func resolve(_ i: FlowInputs) -> ActiveSheet {
        if i.firmwareRunning || i.firmwarePairing { return .firmware }
        if i.pairingRequested { return .pairing }
        if i.accessLimited { return .none }
        if i.firmwareRequested { return .firmware }
        if i.addOpen { return .addDevice }
        if i.settingsOpen { return .settings }
        if i.setupOpen { return .setup }
        return .none
    }

    /// The pairing sheet is presented on top of the others unless the firmware sheet or Settings is up.
    static func pairingPresented(_ i: FlowInputs) -> Bool {
        // SwiftUI cannot stack a sheet on a sibling sheet: wait until Settings, setup or add-device is gone (a locked
        // device closes them first).
        guard i.pairingRequested, !i.settingsOpen, !i.setupOpen, !i.addOpen else { return false }
        return resolve(i) == .pairing
    }
}
