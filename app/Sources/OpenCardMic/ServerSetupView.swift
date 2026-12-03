import SwiftUI
import UIKit

/// The one setup surface. Server (scan or manual, confirm), device (search, found, connecting), five-press pairing and the
/// result are states of this single sheet; nothing is presented on top of it. What it shows comes from `SetupFlow.stage`.
struct SetupSheet: View {
    @ObservedObject var controller: SyncController
    let entry: SetupEntry
    var close: () -> Void

    @State private var route: SetupRoute = .choose
    @State private var serverJustConnected = false
    @State private var deviceJustAdded = false
    @State private var chosenSerial: String?
    @State private var url = ""
    @State private var token = ""
    @State private var cardsAtOpen = 0
    @State private var measured: CGFloat = 0

    private var inputs: SetupInputs {
        return SetupInputs(entry: entry, route: route, hasProposal: controller.proposedSetup != nil,
                           serverConfigured: controller.serverConfig != nil, serverJustConnected: serverJustConnected,
                           addPhase: controller.addPhase, pairingActive: controller.pairingPresented || entry == .pairAgain,
                           deviceJustAdded: deviceJustAdded)
    }

    private var stage: SetupStage { return SetupFlow.stage(inputs) }
    private var deviceName: String { return controller.selectedCard?.name ?? "Device" }

    var body: some View {
        stageView
            .environment(\.sheetHeightSink, { (h: CGFloat) in measured = h })
            .presentationDetents(stage.needsLargeSheet
                                 ? [.large]
                                 : [.height(SheetDetentRule.height(measured: measured, fallback: SheetDetentRule.fallback)), .large])
            .presentationDragIndicator(dismissable ? .visible : .hidden)
            .interactiveDismissDisabled(!dismissable)
            .onAppear {
                cardsAtOpen = controller.pairedCards.count
                url = controller.serverConfig?.url ?? ""
                if entry == .addDevice && controller.addPhase == nil { controller.startAddCard() }
            }
            .onDisappear { finish() }
            .onChange(of: controller.serverConfig) { config in
                guard config != nil else { return }
                serverJustConnected = true
                token = ""
                if SetupFlow.startsDeviceSearch(entry: entry, serverConnectedNow: true, hasCards: !controller.pairedCards.isEmpty) {
                    controller.startAddCard()
                }
            }
            .onChange(of: controller.pairedCards.count) { count in
                if count > cardsAtOpen { deviceJustAdded = true }
            }
            .onChange(of: controller.addPhase) { phase in adoptFirstCandidate(phase) }
            .onChange(of: stage) { announce($0) }
            .onChange(of: controller.pairingPhase) { announce(pairing: $0) }
    }

    /// Dismissal is blocked while connecting to a device and while a server proposal waits for its explicit Connect or Cancel.
    private var dismissable: Bool { return stage != .connectingDevice && stage != .confirmServer }

    // MARK: stages

    @ViewBuilder
    private var stageView: some View {
        switch stage {
        case .chooseServer: chooseServer
        case .scanServer: scanServer
        case .manualServer: manualServer
        case .confirmServer: confirmServer
        case .serverDone:
            ResultStep(kind: .success, deviceName: nil, title: "Server connected", caption: "Ready to upload recordings.",
                       closeLabel: nil, onClose: close, primaryTitle: Copy.Pairing.done, primary: close)
        case .searching: searching
        case .noneFound:
            ResultStep(kind: .neutral, deviceName: nil, title: "No device found",
                       caption: "Keep it nearby and make sure it is on.", closeLabel: Copy.Pairing.cancel, onClose: dismissAll,
                       primaryTitle: "Search Again", primary: { controller.startAddCard() })
        case .found: found
        case .connectingDevice:
            SheetFrame(closeLabel: nil, onClose: dismissAll, content: {
                VStack(spacing: 12) {
                    SheetDeviceArt(small: true, color: controller.cardColors.effective(chosenSerial))
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(Copy.Link.connecting).foregroundColor(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            })
        case .deviceError(let message):
            ResultStep(kind: .failure, deviceName: nil, title: "Couldn't connect to device", caption: message,
                       closeLabel: Copy.Pairing.cancel, onClose: dismissAll, primaryTitle: "Search Again",
                       primary: { controller.startAddCard() })
        case .pairing: pairing
        case .deviceDone:
            ResultStep(kind: .success, deviceName: nil, title: "Device added", caption: Copy.Pairing.successCaption(deviceName),
                       closeLabel: nil, onClose: close, primaryTitle: Copy.Pairing.done, primary: close)
        }
    }

    private var chooseServer: some View {
        SheetFrame(closeLabel: Copy.Pairing.cancel, onClose: dismissAll, content: {
            VStack(spacing: 12) {
                Image(systemName: "externaldrive.badge.icloud")
                    .font(.largeTitle)
                    .foregroundColor(.secondary)
                    .accessibilityHidden(true)
                SheetTitle(text: "Connect Server")
                SheetCaption(text: "Recordings are uploaded to a server you set up yourself.")
                errorLine
            }
        }, actions: {
            PrimaryActionButton(title: "Scan QR Code") {
                controller.clearSetupError()
                controller.setCameraAccess(CameraAccess.current)
                route = .scan
            }
            SecondaryActionButton(title: "Enter Manually") {
                controller.clearSetupError()
                route = .manual
            }
        })
    }

    private var scanServer: some View {
        SheetFrame(closeLabel: Copy.Pairing.cancel, onClose: dismissAll, content: {
            VStack(spacing: 12) {
                SheetTitle(text: "Scan QR Code")
                switch controller.cameraAccess {
                case .authorized, .notDetermined:
                    QRScannerView(onCode: { code in
                        Task { @MainActor in handleCode(code) }
                    }, onAccess: { access in
                        Task { @MainActor in controller.setCameraAccess(access) }
                    })
                    .frame(height: 320)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                case .denied:
                    SheetCaption(text: "Camera access is off.")
                    SecondaryActionButton(title: "Allow in Settings") { controller.openAppSettings() }
                case .unavailable:
                    SheetCaption(text: "Camera unavailable.")
                }
                errorLine
            }
        }, actions: {
            SecondaryActionButton(title: "Enter Manually") {
                controller.clearSetupError()
                route = .manual
            }
        })
    }

    private var manualServer: some View {
        SheetFrame(closeLabel: Copy.Pairing.cancel, onClose: dismissAll, content: {
            VStack(spacing: 12) {
                SheetTitle(text: "Server")
                VStack(alignment: .leading, spacing: 6) {
                    Text("Address").font(.footnote).foregroundColor(.secondary)
                    TextField("https://example.com", text: $url)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .textFieldStyle(.roundedBorder)
                    Text("Key").font(.footnote).foregroundColor(.secondary).padding(.top, 6)
                    SecureField("Access key", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .textFieldStyle(.roundedBorder)
                }
                errorLine
            }
        }, actions: {
            PrimaryActionButton(title: "Continue") { saveManual() }
                .disabled(!canSaveManual)
            SecondaryActionButton(title: "Back") {
                controller.clearSetupError()
                token = ""
                route = .choose
            }
        })
    }

    @ViewBuilder
    private var confirmServer: some View {
        if let proposal = controller.proposedSetup {
            SheetFrame(closeLabel: nil, onClose: dismissAll, content: {
                VStack(spacing: 12) {
                    SheetTitle(text: "Connect to \(proposal.host)?")
                    SheetCaption(text: proposal.config.url)
                    SheetCaption(text: "Only connect to a server you set up yourself.")
                    if let old = proposal.replacingHost {
                        SheetCaption(text: "This replaces the current server (\(old)).")
                    }
                }
            }, actions: {
                PrimaryActionButton(title: "Connect") { controller.confirmProposedSetup() }
                SecondaryActionButton(title: "Cancel") {
                    controller.dismissProposedSetup()
                    if route != .choose || entry == .serverOnly || entry == .full { route = .choose }
                }
            })
        }
    }

    private var searching: some View {
        SheetFrame(closeLabel: Copy.Pairing.cancel, onClose: dismissAll, content: {
            VStack(spacing: 12) {
                SheetDeviceArt(color: nil)
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Looking for your device…").foregroundColor(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        })
        .onAppear {
            if controller.addPhase == nil { controller.startAddCard() }
        }
    }

    @ViewBuilder
    private var found: some View {
        if case .candidates(let list) = controller.addPhase, let candidate = resolve(list) {
            SheetFrame(closeLabel: Copy.Pairing.cancel, onClose: dismissAll, content: {
                VStack(spacing: 12) {
                    SheetDeviceArt(color: controller.cardColors.effective(candidate.serial))
                    SheetTitle(text: candidate.name)
                    Text("SN \(candidate.serial)")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                    if list.count > 1 {
                        Picker("Device", selection: Binding(get: { candidate.serial }, set: { chosenSerial = $0 })) {
                            ForEach(list) { item in Text("\(item.name) · SN \(item.serial)").tag(item.serial) }
                        }
                        .pickerStyle(.menu)
                    }
                }
            }, actions: {
                PrimaryActionButton(title: "Connect") {
                    chosenSerial = candidate.serial
                    controller.confirmCandidate(candidate)
                }
                SecondaryActionButton(title: "Not Now") { dismissAll() }
            })
        }
    }

    /// The pairing attempt stays one mounted view from the intro to the success mark. Unlocking the device that needs
    /// pairing is the user's own tap (Pair on Home, or finishing Add); the attempt starts here at once.
    @ViewBuilder
    private var pairing: some View {
        switch controller.pairingPhase {
        case .intro, .waiting, .authenticating, .success:
            PairingStage(deviceName: deviceName, phase: controller.pairingPhase,
                         installed: controller.pairingContext == .firmwareInstalled, color: controller.selectedColor,
                         closeLabel: Copy.Pairing.close, onCancel: dismissAll, onDone: dismissAll)
                .onAppear {
                    if controller.pairingPhase == .intro { controller.pairDevice(context: controller.pairingContext) }
                }
        case .timedOut:
            ResultStep(kind: .neutral, deviceName: deviceName, title: Copy.Pairing.timedOutTitle, caption: Copy.Pairing.timedOutCaption,
                       closeLabel: Copy.Pairing.close, onClose: dismissAll, primaryTitle: Copy.Pairing.tryAgain,
                       primary: { controller.pairDevice(context: controller.pairingContext) })
        case .refused:
            ResultStep(kind: .neutral, deviceName: deviceName, title: Copy.Pairing.refusedTitle, caption: Copy.Pairing.refusedCaption,
                       closeLabel: Copy.Pairing.close, onClose: dismissAll, primaryTitle: Copy.Pairing.tryAgain,
                       primary: { controller.pairDevice(context: controller.pairingContext) })
        }
    }

    @ViewBuilder
    private var errorLine: some View {
        if let error = controller.setupError {
            Label(error, systemImage: "exclamationmark.circle")
                .font(.subheadline)
                .foregroundColor(.red)
                .multilineTextAlignment(.center)
        }
    }

    // MARK: actions

    private var canSaveManual: Bool {
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return !u.isEmpty && !t.isEmpty && !controller.running
    }

    private func saveManual() {
        controller.clearSetupError()
        _ = controller.saveManualServer(url: url, token: token, name: "")
    }

    private func handleCode(_ code: String) {
        controller.proposeSetup(code, source: .qr)
        route = .choose
    }

    private func resolve(_ list: [Candidate]) -> Candidate? {
        if let serial = chosenSerial, let match = list.first(where: { $0.serial == serial }) { return match }
        return list.first
    }

    private func adoptFirstCandidate(_ phase: AddPhase?) {
        guard chosenSerial == nil, let phase = phase else { return }
        if case .candidates(let list) = phase, let first = list.first { chosenSerial = first.serial }
    }

    /// Cancel, Close, drag away: whatever is running for this sheet stops with it.
    private func dismissAll() { close() }

    private func finish() {
        token = ""
        controller.clearSetupError()
        if SetupFlow.shouldCancelAddOnDismiss(addPhase: controller.addPhase) { controller.cancelAddCard() }
        if controller.pairingPresented || entry == .pairAgain { controller.pairingSheetDismissed() }
    }

    private func announce(_ stage: SetupStage) {
        switch stage {
        case .serverDone: UIAccessibility.post(notification: .announcement, argument: "Server connected")
        case .deviceDone: UIAccessibility.post(notification: .announcement, argument: "Device added")
        default: break
        }
    }

    /// Announces real pairing progress once; success also gets haptic feedback once.
    private func announce(pairing phase: PairingPhase) {
        switch phase {
        case .waiting(let n?):
            UIAccessibility.post(notification: .announcement, argument: PairingFlow.pressesText(n))
        case .success:
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            UIAccessibility.post(notification: .announcement, argument: "Device paired")
        case .timedOut:
            UIAccessibility.post(notification: .announcement, argument: "Pairing timed out")
        case .refused:
            UIAccessibility.post(notification: .announcement, argument: "Pairing declined")
        default:
            break
        }
    }
}

/// Settings' Server rows still present this; it is the server-only entry of the one setup surface.
struct ServerSetupView: View {
    @ObservedObject var controller: SyncController
    var close: () -> Void

    var body: some View {
        SetupSheet(controller: controller, entry: .serverOnly, close: close)
    }
}

/// The confirmation now lives inside the setup sheet; kept so existing call sites compile.
extension View {
    func setupConfirmation(controller: SyncController, active: Bool) -> some View { self }
}
