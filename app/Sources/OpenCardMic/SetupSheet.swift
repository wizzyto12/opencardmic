import SwiftUI
import UIKit

/// The one setup surface. Server (scan or manual, confirm), device (search, found, connecting), five-press pairing and the
/// result are states of this single sheet; nothing is presented on top of it. What it shows comes from `SetupFlow.stage`.
struct SetupSheet: View {
    @ObservedObject var controller: SyncController
    let entry: SetupEntry
    var close: () -> Void

    @State private var route: SetupRoute = UIFixture.setupRoute
    @State private var serverJustConnected = UIFixture.setupServerJustConnected
    @State private var deviceJustAdded = UIFixture.setupDeviceJustAdded
    @State private var chosenSerial: String?
    /// The candidate the user connected to. Its name and colour stay on screen through connecting, pairing and the result.
    @State private var connectedCandidate: Candidate?
    @State private var url = ""
    @State private var token = ""
    @State private var cardsAtOpen = 0
    @State private var measured: CGFloat = 0
    @State private var showFullAddress = false
    @State private var keyboardUp = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var inputs: SetupInputs {
        return SetupInputs(entry: entry, route: route, hasProposal: controller.proposedSetup != nil,
                           serverConfigured: controller.serverConfig != nil, serverJustConnected: serverJustConnected,
                           addPhase: controller.addPhase, pairingActive: controller.pairingPresented || entry == .pairAgain,
                           deviceJustAdded: deviceJustAdded)
    }

    private var stage: SetupStage { return SetupFlow.stage(inputs) }

    /// The one device this sheet is about: the candidate being added (before Add commits it to the selection), else the
    /// selected device. Name and colour both come from it, so they never disagree.
    private var subject: (serial: String?, name: String) {
        if let candidate = connectedCandidate ?? (stage == .found ? resolve(candidateList) : nil) {
            return (candidate.serial, candidate.name)
        }
        if stage == .searching || stage == .noneFound { return (nil, "Device") }
        return (controller.selectedSerial, controller.selectedCard?.name ?? "Device")
    }
    private var deviceName: String { return subject.name }

    var body: some View {
        stageView
            .tint(BoardColor.link)
            .environment(\.sheetHeightSink, { (h: CGFloat) in measured = h })
            .presentationDetents(detents)
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboardUp = true }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardUp = false }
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
            .onChange(of: stage) { newStage in
                announce(newStage)
                startSearchIfNeeded()
            }
            .onChange(of: controller.pairingPhase) { announce(pairing: $0) }
    }

    /// One content-sized detent (at least the board's 490 pt plus the bottom inset, added once). The whole sheet only when the
    /// keyboard is up on the manual step or the text is at an accessibility size; never an extra blank area otherwise.
    private var detents: Set<PresentationDetent> {
        let fit = PresentationDetent.height(SetupSheetHeight.detent(measured: measured, bottomInset: SheetInsets.bottom))
        if SetupFlow.needsLargeSheet(stage: stage, keyboardUp: keyboardUp, accessibility: typeSize.isAccessibilitySize) {
            return [.large]
        }
        return typeSize.isAccessibilitySize ? [fit, .large] : [fit]
    }

    /// Dismissal is blocked while connecting to a device and while a server proposal waits for its explicit Connect or Cancel.
    private var dismissable: Bool { return stage != .connectingDevice && stage != .confirmServer }

    // MARK: stages

    private var title: String { return SetupDeviceCopy.navTitle(entry: entry, stage: stage) }
    private var deviceModel: SetupDeviceModel? {
        return SetupDeviceCopy.model(stage: stage, pairing: controller.pairingPhase, deviceName: deviceName,
                                     scanSettled: controller.addScanSettled, syncing: controller.running)
    }

    /// One branch for every device stage keeps the art and the five marks mounted from the search to the result; the server
    /// steps are their own views.
    @ViewBuilder
    private var stageView: some View {
        if let model = deviceModel {
            deviceStage(model)
        } else {
            switch stage {
            case .chooseServer: chooseServer
            case .scanServer: scanServer
            case .manualServer: manualServer
            case .confirmServer: confirmServer
            default: serverDone
            }
        }
    }

    private func deviceStage(_ model: SetupDeviceModel) -> some View {
        let candidates = candidateList
        let colorSerial = subject.serial
        return SetupFrame(title: title, cancelVisible: model.canCancel, onCancel: dismissAll, content: {
            VStack(spacing: 0) {
                SetupDeviceView(model: model, color: controller.cardColors.effective(colorSerial))
                if stage == .found, candidates.count > 1, let current = resolve(candidates) {
                    Picker("Device", selection: Binding(get: { current.serial }, set: { chosenSerial = $0 })) {
                        ForEach(candidates) { item in Text("\(item.name) · SN \(item.serial)").tag(item.serial) }
                    }
                    .pickerStyle(.menu)
                    .padding(.top, 8)
                }
            }
        }, actions: {
            Group {
                if let action = model.action {
                    SetupPrimaryButton(title: action.title) { perform(action) }
                } else {
                    Color.clear
                }
            }
            .frame(minHeight: SetupMetrics.actionsMinHeight)
            .padding(.top, 24)
        })
    }

    private var chooseServer: some View {
        SetupFrame(title: title, onCancel: dismissAll, content: {
            VStack(spacing: 0) {
                SetupServerSymbol()
                SetupTitle(text: Copy.Setup.chooseTitle, centered: true)
                errorLine.padding(.top, 12)
            }
        }, actions: {
            VStack(spacing: 10) {
                SetupPrimaryButton(title: Copy.Setup.scanQR) {
                    controller.clearSetupError()
                    controller.setCameraAccess(CameraAccess.current)
                    route = .scan
                }
                SetupSecondaryButton(title: Copy.Setup.enterManually) {
                    controller.clearSetupError()
                    route = .manual
                }
            }
            .padding(.top, 24)
        })
    }

    private var scanServer: some View {
        SetupFrame(title: title, onCancel: dismissAll, backVisible: true, onBack: backToChoice, content: {
            VStack(spacing: 0) {
                scanner
                    .padding(.top, 30)
                    .padding(.bottom, 18)
                SetupTitle(text: Copy.Setup.scanTitle)
                SetupCaption(text: Copy.Setup.scanCaption)
                errorLine.padding(.top, 12)
            }
        }, actions: {
            HStack {
                Button(Copy.Setup.enterManually) {
                    controller.clearSetupError()
                    route = .manual
                }
                .font(.body.weight(.medium))
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                Spacer(minLength: 0)
            }
            .padding(.top, 12)
        })
    }

    /// The camera in the board's 1.4:1 rounded frame, with the square scan mark over it.
    private var scanner: some View {
        ZStack {
            Color(red: 0x11 / 255, green: 0x11 / 255, blue: 0x14 / 255)
            switch controller.cameraAccess {
            case .authorized, .notDetermined:
                QRScannerView(onCode: { code in
                    Task { @MainActor in handleCode(code) }
                }, onAccess: { access in
                    Task { @MainActor in controller.setCameraAccess(access) }
                })
            case .denied, .unavailable:
                VStack {
                    Spacer()
                    Text(controller.cameraAccess == .denied ? Copy.Setup.cameraDenied : Copy.Setup.cameraUnavailable)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                }
            }
            RoundedRectangle(cornerRadius: SetupMetrics.scannerRadius, style: .continuous)
                .strokeBorder(Color(red: 0xb6 / 255, green: 0xb6 / 255, blue: 0xbf / 255), lineWidth: 2)
                .frame(width: 120, height: 120)
                .overlay(Image(systemName: "qrcode").font(.system(size: 44)).foregroundColor(Color(white: 0.87)).opacity(controller.cameraAccess == .authorized ? 0 : 1))
                .accessibilityHidden(true)
        }
        .aspectRatio(1.4, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: SetupMetrics.scannerRadius, style: .continuous))
        .accessibilityLabel("Camera preview")
    }

    private var manualServer: some View {
        SetupFrame(title: title, onCancel: dismissAll, backVisible: true, onBack: backToChoice, content: {
            VStack(alignment: .leading, spacing: 0) {
                SetupTitle(text: Copy.Setup.manualTitle)
                fieldLabel(Copy.Setup.address).padding(.top, 16)
                TextField("https://example.com", text: $url)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .setupField()
                    .padding(.top, 7)
                fieldLabel(Copy.Setup.accessKey).padding(.top, 16)
                SecureField(Copy.Setup.accessKey, text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .setupField()
                    .padding(.top, 7)
                errorLine.padding(.top, 12)
            }
        }, actions: {
            SetupPrimaryButton(title: Copy.Setup.continueTitle) { saveManual() }
                .disabled(!canSaveManual)
                .padding(.top, 16)
        })
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundColor(BoardColor.secondaryText)
    }

    @ViewBuilder
    private var confirmServer: some View {
        if let proposal = controller.proposedSetup {
            SetupFrame(title: title, onCancel: { controller.dismissProposedSetup(); dismissAll() }, backVisible: true,
                       onBack: { controller.dismissProposedSetup(); route = .choose }, content: {
                VStack(spacing: 0) {
                    SetupServerSymbol()
                    SetupTitle(text: Copy.Setup.confirmTitle)
                    Text(proposal.host)
                        .font(.system(size: 17, weight: .semibold))
                        .tracking(-0.3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 18)
                    DisclosureGroup(isExpanded: $showFullAddress) {
                        Text(proposal.config.url)
                            .font(.subheadline)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 4)
                    } label: {
                        Text(Copy.Setup.fullAddress)
                            .font(.footnote)
                            .foregroundColor(BoardColor.link)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .padding(.top, 14)
                    SetupCaption(text: Copy.Setup.confirmCaption).padding(.top, 6)
                    if let old = proposal.replacingHost {
                        Text(Copy.Setup.replaces(old))
                            .font(.footnote)
                            .foregroundColor(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 10)
                    }
                    errorLine.padding(.top, 12)
                }
            }, actions: {
                SetupPrimaryButton(title: Copy.Setup.connect) { controller.confirmProposedSetup() }
                    .padding(.top, 24)
            })
        }
    }

    private var serverDone: some View {
        SetupFrame(title: title, cancelVisible: false, onCancel: dismissAll, content: {
            VStack(spacing: 0) {
                SetupSuccessIcon()
                SetupTitle(text: Copy.Setup.serverDoneTitle, centered: true)
                SetupCaption(text: Copy.Setup.serverDoneCaption, centered: true)
            }
        }, actions: {
            SetupPrimaryButton(title: Copy.Setup.done, action: close)
                .padding(.top, 24)
        })
    }

    @ViewBuilder
    private var errorLine: some View {
        if let error = controller.setupError {
            Label(error, systemImage: "exclamationmark.circle")
                .font(.subheadline)
                .foregroundColor(BoardColor.destructive)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: device actions

    private var candidateList: [Candidate] {
        if case .candidates(let list) = controller.addPhase { return list }
        return []
    }

    private func perform(_ action: SetupDeviceAction) {
        switch action {
        case .connect:
            guard let candidate = resolve(candidateList) else { return }
            chosenSerial = candidate.serial
            connectedCandidate = candidate
            controller.confirmCandidate(candidate)
        case .done:
            dismissAll()
        case .searchAgain:
            connectedCandidate = nil
            controller.startAddCard()
        case .tryAgain:
            switch stage {
            case .pairing: controller.pairDevice(context: controller.pairingContext, source: .retry)
            default:
                connectedCandidate = nil
                controller.startAddCard()
            }
        }
    }

    /// Only the device search starts from the view. A pairing attempt is started by the controller, from a request it
    /// holds, never because this sheet appeared.
    private func startSearchIfNeeded() {
        if stage == .searching && controller.addPhase == nil { controller.startAddCard() }
    }

    private func backToChoice() {
        controller.clearSetupError()
        token = ""
        route = .choose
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
    private func dismissAll() {
        if controller.pairingPresented || entry == .pairAgain { controller.pairingSheetDismissed() }
        close()
    }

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
