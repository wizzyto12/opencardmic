import SwiftUI

enum SetupRoute: Hashable {
    case manual
}

struct ServerSetupView: View {
    @ObservedObject var controller: SyncController
    var close: () -> Void

    @State private var path: [SetupRoute] = []
    @State private var showScanner = false

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                Section {
                    Button { startScan() } label: {
                        Label("Scan QR Code", systemImage: "qrcode.viewfinder")
                    }
                    NavigationLink(value: SetupRoute.manual) {
                        Text("Enter Manually")
                    }
                } footer: {
                    if let error = controller.setupError {
                        Label(error, systemImage: "exclamationmark.circle")
                            .foregroundColor(.red)
                    }
                }
            }
            .navigationTitle("Connect Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { close() }
                }
            }
            .onChange(of: path) { _ in controller.clearSetupError() }
            .navigationDestination(for: SetupRoute.self) { _ in
                ManualServerForm(controller: controller, close: close)
            }
            .fullScreenCover(isPresented: $showScanner) {
                ScannerScreen(controller: controller,
                              onCode: { code in handleCode(code) },
                              onCancel: { showScanner = false },
                              onManual: {
                                  showScanner = false
                                  startManual()
                              })
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .setupConfirmation(controller: controller, active: true)
        .onChange(of: controller.serverConfig) { _ in
            close()
        }
        .onDisappear {
            controller.clearSetupError()
        }
    }

    private func startScan() {
        controller.clearSetupError()
        controller.setCameraAccess(CameraAccess.current)
        showScanner = true
    }

    private func startManual() {
        controller.clearSetupError()
        path.append(.manual)
    }

    private func handleCode(_ code: String) {
        controller.proposeSetup(code, source: .qr)
        showScanner = false
    }
}

struct ScannerScreen: View {
    @ObservedObject var controller: SyncController
    var onCode: (String) -> Void
    var onCancel: () -> Void
    var onManual: () -> Void

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Scan QR Code")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { onCancel() }
                    }
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch controller.cameraAccess {
        case .authorized, .notDetermined:
            ZStack {
                Color.black.ignoresSafeArea()
                QRScannerView(onCode: { code in
                    Task { @MainActor in onCode(code) }
                }, onAccess: { access in
                    Task { @MainActor in controller.setCameraAccess(access) }
                })
                .ignoresSafeArea()
            }
        case .denied:
            CameraProblemView(title: "Camera access is off", symbol: "lock") {
                Button("Allow in Settings") { controller.openAppSettings() }
                Button("Enter Manually") { onManual() }
            }
        case .unavailable:
            CameraProblemView(title: "Camera unavailable", symbol: "camera") {
                Button("Enter Manually") { onManual() }
            }
        }
    }
}

struct CameraProblemView<Actions: View>: View {
    var title: String
    var symbol: String
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        if #available(iOS 17.0, *) {
            ContentUnavailableView {
                Label(title, systemImage: symbol)
            } actions: {
                actions()
            }
        } else {
            ScrollView {
                VStack(spacing: 16) {
                    Image(systemName: symbol)
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                        .accessibilityHidden(true)
                    Text(title).font(.headline)
                    actions().buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity)
                .padding()
            }
        }
    }
}

struct ManualServerForm: View {
    @ObservedObject var controller: SyncController
    var close: () -> Void

    @State private var url: String
    @State private var token = ""

    init(controller: SyncController, close: @escaping () -> Void) {
        self.controller = controller
        self.close = close
        _url = State(initialValue: controller.serverConfig?.url ?? "")
    }

    private var canSave: Bool {
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return !u.isEmpty && !t.isEmpty && !controller.running
    }

    var body: some View {
        Form {
            Section("Address") {
                TextField("https://example.com", text: $url)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
            }
            Section("Key") {
                SecureField("Access key", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
            }
            if let error = controller.setupError {
                Section {
                    Label(error, systemImage: "exclamationmark.circle")
                        .foregroundColor(.red)
                }
            }
        }
        .navigationTitle("Server")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
                    .disabled(!canSave)
            }
        }
        .onDisappear { token = "" }
    }

    private func save() {
        controller.clearSetupError()
        if controller.saveManualServer(url: url, token: token, name: "") {
            token = ""
            close()
        }
    }
}

struct SetupConfirmationSheet: View {
    let proposal: ProposedSetup
    var onConnect: () -> Void
    var onCancel: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Server") {
                        Text(proposal.host).textSelection(.enabled)
                    }
                    LabeledContent("Server address") {
                        Text(proposal.config.url)
                            .textSelection(.enabled)
                            .multilineTextAlignment(.trailing)
                    }
                } header: {
                    Text("Upload recordings to this server?")
                        .textCase(nil)
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Only connect to a server you set up yourself.")
                        if let old = proposal.replacingHost {
                            Text("Replaces the current server (\(old)).")
                        }
                    }
                }
                Section {
                    Button("Connect to \(proposal.host)") { onConnect() }
                    Button("Cancel", role: .cancel) { onCancel() }
                }
            }
            .navigationTitle("Connect Server")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled()
    }
}

struct SetupConfirmationModifier: ViewModifier {
    @ObservedObject var controller: SyncController
    var active: Bool

    func body(content: Content) -> some View {
        content.sheet(item: Binding(get: { active ? controller.proposedSetup : nil },
                                    set: { if $0 == nil && active { controller.dismissProposedSetup() } })) { proposal in
            SetupConfirmationSheet(proposal: proposal,
                                   onConnect: { controller.confirmProposedSetup() },
                                   onCancel: { controller.dismissProposedSetup() })
        }
    }
}

extension View {
    func setupConfirmation(controller: SyncController, active: Bool) -> some View {
        modifier(SetupConfirmationModifier(controller: controller, active: active))
    }
}
