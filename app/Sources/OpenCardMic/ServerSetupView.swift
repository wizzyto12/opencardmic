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
            ScrollView {
                VStack(spacing: 24) {
                    Image(systemName: "qrcode.viewfinder")
                        .font(.system(size: 88, weight: .thin))
                        .foregroundColor(.secondary)
                        .padding(.top, 24)
                        .accessibilityHidden(true)
                    Button { startScan() } label: {
                        Label("Scan QR Code", systemImage: "qrcode.viewfinder")
                    }
                    .buttonStyle(TileProminentStyle())
                    Button { startManual() } label: {
                        Text("Enter Manually")
                    }
                    .buttonStyle(TileSecondaryStyle())
                    if let error = controller.setupError {
                        Label(error, systemImage: "exclamationmark.circle")
                            .font(.subheadline)
                            .foregroundColor(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 26)
            }
            .navigationTitle("Connect Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") { close() }
                }
            }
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
                    ToolbarItem(placement: .navigationBarLeading) {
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
            VStack(spacing: 16) {
                Image(systemName: "lock")
                    .font(.largeTitle)
                    .foregroundColor(.secondary)
                    .accessibilityHidden(true)
                Text("Camera access is off")
                    .font(.title3.weight(.semibold))
                Button("Allow in Settings") { controller.openAppSettings() }
                    .buttonStyle(TileProminentStyle())
                Button("Enter Manually") { onManual() }
                    .buttonStyle(TileSecondaryStyle())
            }
            .padding(26)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .unavailable:
            VStack(spacing: 16) {
                Text("Camera unavailable")
                    .font(.title3.weight(.semibold))
                Button("Enter Manually") { onManual() }
                    .buttonStyle(TileProminentStyle())
            }
            .padding(26)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            Section {
                Button { save() } label: {
                    Text("Save")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!canSave)
            }
            .listRowBackground(Color.clear)
        }
        .navigationTitle("Server")
        .navigationBarTitleDisplayMode(.inline)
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
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Upload recordings to this server?")
                        .font(.title2.bold())
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Server")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                        Text(proposal.host)
                            .font(.title3.weight(.semibold))
                            .textSelection(.enabled)
                        Text(proposal.config.url)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                    }
                    Text("Recordings from your devices will be uploaded to this server. Only connect to a server you set up yourself.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    if let old = proposal.replacingHost {
                        Text("This replaces the current server (\(old)).")
                            .font(.subheadline)
                    }
                    Button { onConnect() } label: {
                        Text("Connect to \(proposal.host)")
                    }
                    .buttonStyle(TileProminentStyle())
                    Button { onCancel() } label: {
                        Text("Cancel")
                    }
                    .buttonStyle(TileSecondaryStyle())
                }
                .padding(26)
            }
            .navigationTitle("Connect Server")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.large])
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
