import SwiftUI

struct ContentView: View {
    @ObservedObject var controller: SyncController
    @Environment(\.scenePhase) private var scenePhase

    @State private var showSettings = false
    @State private var setupEntry: SetupEntry?
    @State private var showFirmware = false
    @State private var addAfterSettings = false
    @State private var serverAfterSettings = false

    var body: some View {
        NavigationStack {
            HomeView(controller: controller, openSetup: { openServerSetup() }, openFirmware: { showFirmware = true },
                     openSettings: { showSettings = true })
                // Home draws its own title row (title and round settings button on one line); no system bar.
                .toolbar(.hidden, for: .navigationBar)
                .sheet(item: setupEntryBinding, onDismiss: setupDismissed) { entry in
                    SetupSheet(controller: controller, entry: entry, close: { setupEntry = nil })
                }
                .sheet(isPresented: $showFirmware) {
                    FirmwareUpdateSheet(controller: controller, close: { showFirmware = false })
                }
        }
        .tint(.blue)
        .sheet(isPresented: $showSettings, onDismiss: settingsDismissed) {
            SettingsView(controller: controller, onAddDevice: {
                addAfterSettings = true
                showSettings = false
            }, onServerSetup: {
                serverAfterSettings = true
                showSettings = false
            })
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active: controller.setScenePhase(.active)
            case .inactive: controller.setScenePhase(.inactive)
            case .background: controller.setScenePhase(.background)
            @unknown default: break
            }
        }
        .onChange(of: controller.addPhase) { phase in
            if phase != nil && setupEntry == nil && !showSettings { setupEntry = .addDevice }
        }
        .onChange(of: controller.proposedSetup) { proposal in
            guard proposal != nil, setupEntry == nil else { return }
            if showSettings {
                serverAfterSettings = true
                showSettings = false
            } else {
                openServerSetup()
            }
        }
        .onChange(of: FlowCoordinator.setupShouldOpenForPairing(flowInputs)) { open in
            if open { setupEntry = .pairAgain }
        }
        .onChange(of: controller.firmwareAttention) { attention in
            if attention && !showSettings { showFirmware = true }
        }
        .onChange(of: controller.accessLimited) { limited in
            // A device that turns out to be locked takes every other screen away; only pairing remains.
            guard limited else { return }
            showSettings = false
            addAfterSettings = false
            if controller.firmwareModel.state == .ready { showFirmware = false }
        }
        .onChange(of: controller.pairingPresented) { presented in
            if presented { showFirmware = false }
        }
        .onChange(of: controller.setupError) { error in
            if error != nil && !showSettings && setupEntry == nil {
                setupEntry = SetupFlow.entryForServerAction(hasCards: !controller.pairedCards.isEmpty)
            }
        }
        .onAppear {
            if UIFixture.active {
                openFixturePresentation()
                return
            }
            if FlowCoordinator.setupShouldOpenForPairing(flowInputs) { setupEntry = .pairAgain }
            controller.recheckFirmwareOnForeground()
            controller.autoSyncNow()
            controller.startStatusLoop()
            controller.startNetworkWatcher()
        }
    }

    /// Closing the setup sheet by any route (Done, Cancel, a drag) first withdraws the pairing request. The sheet's own
    /// teardown runs later; until then a still-open request would make the coordinator open the sheet again.
    private var setupEntryBinding: Binding<SetupEntry?> {
        return Binding(get: { setupEntry }, set: { entry in
            if entry == nil, setupEntry != nil, controller.pairingPresented { controller.pairingSheetDismissed() }
            setupEntry = entry
        })
    }

    private var flowInputs: FlowInputs {
        var running = false
        var pairing = false
        switch controller.firmwareModel.state {
        case .running: running = true
        case .pairing: pairing = true
        default: break
        }
        return FlowInputs(accessLimited: controller.accessLimited, pairingRequested: controller.pairingPresented,
                          firmwareRequested: showFirmware, firmwareRunning: running && showFirmware,
                          firmwarePairing: pairing && showFirmware, settingsOpen: showSettings, setupOpen: setupEntry != nil)
    }

    /// Screenshot run only (`-UIFixture`, DEBUG builds): opens the sheet the fixture is about.
    private func openFixturePresentation() {
        switch UIFixture.presentation {
        case .home: break
        case .setup(let entry): setupEntry = entry
        case .firmware: showFirmware = true
        case .settings: showSettings = true
        }
    }

    private func openServerSetup() {
        setupEntry = SetupFlow.entryForServerAction(hasCards: !controller.pairedCards.isEmpty)
    }

    private func settingsDismissed() {
        if serverAfterSettings {
            serverAfterSettings = false
            openServerSetup()
        } else if addAfterSettings {
            addAfterSettings = false
            controller.startAddCard()
        }
    }

    private func setupDismissed() {
        // Whatever the sheet was running stops with it (the sheet also cleans up on its own disappearance).
        if SetupFlow.shouldCancelAddOnDismiss(addPhase: controller.addPhase) { controller.cancelAddCard() }
    }
}
