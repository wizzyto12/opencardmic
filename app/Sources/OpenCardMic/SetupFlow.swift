import Foundation

/// Why the one setup sheet was opened. The sheet never changes its entry while it is up; everything after it is a state.
enum SetupEntry: String, Identifiable, Equatable {
    /// Connect or change the server only.
    case serverOnly
    /// Server first (nothing connected yet), then straight on to finding a device.
    case full
    /// A server exists: find and add a device.
    case addDevice
    /// A device that needs its five-press pairing again.
    case pairAgain
    var id: String { return rawValue }
}

enum SetupRoute: Equatable { case choose, scan, manual }

enum SetupStage: Equatable {
    case chooseServer, scanServer, manualServer, confirmServer, serverDone
    case searching, noneFound, found, connectingDevice
    case deviceError(String)
    case pairing
    case deviceDone

}

struct SetupInputs: Equatable {
    var entry: SetupEntry
    var route: SetupRoute = .choose
    var hasProposal = false
    var serverConfigured = false
    /// A server was confirmed while this sheet was up.
    var serverJustConnected = false
    var addPhase: AddPhase? = nil
    /// The controller wants the pairing step (a locked device, or a fresh add that needs pairing).
    var pairingActive = false
    /// A device was added while this sheet was up and needs nothing more.
    var deviceJustAdded = false
}

enum SetupFlow {
    /// Whether the sheet must be the whole screen: the manual step while the keyboard is up, or any step at an accessibility
    /// text size. Every other state hugs its content (at least the board's 490 pt).
    static func needsLargeSheet(stage: SetupStage, keyboardUp: Bool, accessibility: Bool) -> Bool {
        if accessibility { return stage == .manualServer }
        return stage == .manualServer && keyboardUp
    }

    /// One function decides what the sheet shows, from what really happened; nothing is timed.
    static func stage(_ i: SetupInputs) -> SetupStage {
        if i.pairingActive { return .pairing }
        if i.hasProposal { return .confirmServer }
        switch i.entry {
        case .pairAgain:
            return .pairing
        case .serverOnly:
            if i.serverJustConnected { return .serverDone }
            return serverStage(i.route)
        case .full:
            if i.serverJustConnected && i.addPhase == nil && !i.deviceJustAdded { return deviceStage(i) }
            if !i.serverConfigured { return serverStage(i.route) }
            return deviceStage(i)
        case .addDevice:
            return deviceStage(i)
        }
    }

    private static func serverStage(_ route: SetupRoute) -> SetupStage {
        switch route {
        case .choose: return .chooseServer
        case .scan: return .scanServer
        case .manual: return .manualServer
        }
    }

    private static func deviceStage(_ i: SetupInputs) -> SetupStage {
        guard let phase = i.addPhase else { return i.deviceJustAdded ? .deviceDone : .searching }
        switch phase {
        case .scanning: return .searching
        case .noneFound: return .noneFound
        case .candidates: return .found
        case .connecting: return .connectingDevice
        case .error(let message): return .deviceError(message)
        }
    }

    /// After a server is confirmed in the full entry the device search starts by itself.
    static func startsDeviceSearch(entry: SetupEntry, serverConnectedNow: Bool, hasCards: Bool) -> Bool {
        return entry == .full && serverConnectedNow && !hasCards
    }

    /// Where Home's server action opens: first-run setup continues to the device, a later change stays on the server.
    static func entryForServerAction(hasCards: Bool) -> SetupEntry {
        return hasCards ? .serverOnly : .full
    }

    /// What the add and pair paths must cancel when the sheet goes away without finishing.
    static func shouldCancelAddOnDismiss(addPhase: AddPhase?) -> Bool {
        guard let phase = addPhase else { return false }
        switch phase {
        case .scanning, .candidates, .connecting, .noneFound, .error: return true
        }
    }
}
