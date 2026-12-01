import SwiftUI

struct SettingsView: View {
    @ObservedObject var controller: SyncController
    var onAddDevice: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var path: [String] = []
    @State private var showSetup = false
    @State private var showRemoveServer = false
    @State private var forgetTarget: PairedCard?
    @State private var copied = false

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                serverSection
                syncSection
                devicesSection
                logSection
                versionSection
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .navigationDestination(for: String.self) { serial in
                DeviceInfoView(controller: controller, serial: serial, onGone: { path.removeAll() })
            }
            .sheet(isPresented: $showSetup) {
                ServerSetupView(controller: controller, close: { showSetup = false })
            }
            .confirmationDialog("Remove Server?",
                                isPresented: $showRemoveServer,
                                titleVisibility: .visible) {
                Button("Remove", role: .destructive) { controller.clearServer() }
                Button("Cancel", role: .cancel) {}
            } message: {
                if let cfg = controller.serverConfig {
                    Text("\(cfg.name)\n\(cfg.url)")
                }
            }
            .forgetDeviceDialog(controller: controller, target: $forgetTarget, onForgotten: {})
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    // MARK: server

    @ViewBuilder
    private var serverSection: some View {
        Section("Server") {
            if let cfg = controller.serverConfig {
                VStack(alignment: .leading, spacing: 6) {
                    ViewThatFits {
                        HStack(alignment: .firstTextBaseline) {
                            Text(cfg.name).font(.body.weight(.semibold))
                            Spacer(minLength: 8)
                            ServerStatusLabel(status: controller.serverStatus)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(cfg.name).font(.body.weight(.semibold))
                            ServerStatusLabel(status: controller.serverStatus)
                        }
                    }
                    Text(cfg.url)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }
                if controller.serverStatus == .unreachable {
                    Button("Retry") { controller.recheckServer() }
                        .disabled(controller.running)
                }
                Button("Change Server") { showSetup = true }
                    .disabled(controller.running)
                Button("Remove", role: .destructive) { showRemoveServer = true }
                    .disabled(controller.running)
            } else {
                Text("No server connected")
                    .foregroundColor(.secondary)
                Button { showSetup = true } label: {
                    Label("Connect Server", systemImage: "qrcode")
                }
            }
        }
    }

    private var syncSection: some View {
        Section("Sync") {
            Toggle("Automatic", isOn: $controller.autoSync)
        }
    }

    // MARK: devices

    private var devicesSection: some View {
        Section("Devices") {
            ForEach(controller.pairedCards) { card in
                deviceRow(card)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            forgetTarget = card
                        } label: {
                            Label("Forget", systemImage: "trash")
                        }
                        .disabled(!controller.canForget(card.serial))
                    }
                    .accessibilityAction(named: "Forget") {
                        if controller.canForget(card.serial) { forgetTarget = card }
                    }
            }
            Button { onAddDevice() } label: {
                Label("Add Device", systemImage: "plus")
            }
            .disabled(controller.running || controller.addPhase != nil)
        }
    }

    private func metaLine(_ meta: CardMeta?) -> String? {
        guard let meta = meta else { return nil }
        var parts: [String] = []
        if let b = meta.battery { parts.append("Last battery: \(b)%") }
        if let f = meta.firmware, !f.isEmpty { parts.append(f) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func deviceRow(_ card: PairedCard) -> some View {
        let selected = card.serial == controller.selectedSerial
        let meta = metaLine(controller.cardMeta[card.serial])
        return HStack(spacing: 8) {
            Button {
                controller.selectCard(card.serial)
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(card.name)
                            .font(.headline)
                            .foregroundColor(.primary)
                        Text("SN \(card.serial)")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.leading)
                        if let meta = meta {
                            Text(meta)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer(minLength: 4)
                    if selected {
                        Image(systemName: "checkmark")
                            .foregroundColor(.blue)
                            .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(controller.running || controller.addPhase != nil)
            .accessibilityLabel("\(card.name), serial number \(card.serial)")
            .accessibilityValue(selected ? "Selected" : (meta ?? ""))
            .accessibilityAddTraits(selected ? .isSelected : [])

            Button {
                path.append(card.serial)
            } label: {
                Image(systemName: "info.circle")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Device info for \(card.name)")
        }
    }

    // MARK: log

    @ViewBuilder
    private var logSection: some View {
        Section("Log") {
            Button { copyLog() } label: {
                Label(copied ? "Copied" : "Copy Log",
                      systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .disabled(controller.logLines.isEmpty)
            if !controller.logLines.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(controller.logLines.suffix(30).enumerated()), id: \.offset) { item in
                        Text(item.element)
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func copyLog() {
        controller.copyLog()
        copied = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copied = false
        }
    }

    // MARK: version

    private var versionText: String? {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String
        let build = info?["CFBundleVersion"] as? String
        switch (short, build) {
        case let (s?, b?): return "Version \(s) (\(b))"
        case let (s?, nil): return "Version \(s)"
        case let (nil, b?): return "Build \(b)"
        default: return nil
        }
    }

    @ViewBuilder
    private var versionSection: some View {
        if let text = versionText {
            Section {
                Text(text)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .listRowBackground(Color.clear)
        }
    }
}

struct ServerStatusLabel: View {
    var status: ServerStatus

    var body: some View {
        switch status {
        case .notConfigured:
            Text("No server connected")
                .font(.subheadline)
                .foregroundColor(.secondary)
        case .checking:
            HStack(spacing: 6) {
                ProgressView()
                Text("Checking server…").font(.subheadline)
            }
        case .ok:
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text("Connected").font(.subheadline)
            }
        case .unreachable:
            Label("Server unavailable", systemImage: "exclamationmark.triangle")
                .font(.subheadline)
                .foregroundColor(.secondary)
        case .unauthorized:
            Label("Wrong server key", systemImage: "key")
                .font(.subheadline)
                .foregroundColor(.red)
        }
    }
}

struct DeviceInfoView: View {
    @ObservedObject var controller: SyncController
    var serial: String
    var onGone: () -> Void

    @State private var forgetTarget: PairedCard?

    private var card: PairedCard? {
        return controller.pairedCards.first { $0.serial == serial }
    }

    var body: some View {
        if let card = card {
            form(card)
        } else {
            Color.clear
                .onAppear { onGone() }
        }
    }

    private func form(_ card: PairedCard) -> some View {
        let meta = controller.cardMeta[serial]
        return Form {
            Section {
                LabeledContent("Name", value: card.name)
                LabeledContent("Serial Number") {
                    Text(card.serial)
                        .textSelection(.enabled)
                        .multilineTextAlignment(.trailing)
                }
                if let firmware = meta?.firmware, !firmware.isEmpty {
                    LabeledContent("Firmware", value: firmware)
                }
                if let battery = meta?.battery {
                    LabeledContent("Battery") {
                        Text("\(battery)% last seen")
                            .accessibilityLabel("Battery at last connection: \(battery) percent")
                    }
                }
            }
            Section {
                Button("Forget This Device", role: .destructive) {
                    forgetTarget = card
                }
                .frame(minHeight: 44)
                .disabled(!controller.canForget(card.serial))
            }
        }
        .navigationTitle("Device Info")
        .navigationBarTitleDisplayMode(.inline)
        .forgetDeviceDialog(controller: controller, target: $forgetTarget, onForgotten: onGone)
    }
}
