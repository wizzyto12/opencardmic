import SwiftUI

struct ContentView: View {
    @ObservedObject var controller: SyncController
    @Environment(\.scenePhase) private var scenePhase

    @State private var showSettings = false
    @State private var showSetup = false
    @State private var showFirmware = false
    @State private var addSheetShown = false
    @State private var addAfterSettings = false

    var body: some View {
        NavigationStack {
            HomeView(controller: controller, openSetup: { showSetup = true }, openFirmware: { showFirmware = true })
                .navigationTitle("OpenCardMic")
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        // Not even present while the device is locked.
                        if !controller.accessLimited {
                            Button { showSettings = true } label: {
                                Image(systemName: "gearshape")
                            }
                            .accessibilityLabel("Settings")
                            .disabled(controller.addPhase != nil)
                        }
                    }
                }
                .sheet(isPresented: $showSetup) {
                    ServerSetupView(controller: controller, close: { showSetup = false })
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
            })
        }
        .background(
            Color.clear
                .sheet(isPresented: Binding(get: { FlowCoordinator.pairingPresented(flowInputs) },
                                            set: { if !$0 { controller.pairingSheetDismissed() } })) {
                    PairingSheet(controller: controller)
                }
        )
        .background(
            Color.clear
                .sheet(isPresented: $addSheetShown, onDismiss: addSheetDismissed) {
                    AddDeviceSheet(controller: controller)
                }
        )
        .setupConfirmation(controller: controller, active: !showSettings && !showSetup)
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active: controller.setScenePhase(.active)
            case .inactive: controller.setScenePhase(.inactive)
            case .background: controller.setScenePhase(.background)
            @unknown default: break
            }
        }
        .onChange(of: controller.addPhase) { phase in
            updateAddSheet(phase)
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
            if error != nil && !showSettings && !showSetup {
                showSetup = true
            }
        }
        .onAppear {
            controller.recheckFirmwareOnForeground()
            controller.autoSyncNow()
        }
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
                          firmwarePairing: pairing && showFirmware, settingsOpen: showSettings, setupOpen: showSetup,
                          addOpen: addSheetShown)
    }

    private func settingsDismissed() {
        if addAfterSettings {
            addAfterSettings = false
            controller.startAddCard()
        }
    }

    private func updateAddSheet(_ phase: AddPhase?) {
        guard let phase = phase else {
            addSheetShown = false
            return
        }
        switch phase {
        case .candidates:
            addSheetShown = true
        case .scanning, .noneFound:
            addSheetShown = false
        case .connecting, .error:
            break
        }
    }

    private func addSheetDismissed() {
        guard let phase = controller.addPhase else { return }
        switch phase {
        case .candidates, .connecting, .error:
            controller.cancelAddCard()
        case .scanning, .noneFound:
            break
        }
    }
}
