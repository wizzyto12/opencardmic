import SwiftUI

enum SettingsRoute: Hashable {
    case device(String)
    case logs
    case firmware
}

struct SettingsView: View {
    @ObservedObject var controller: SyncController
    var onAddDevice: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var path: [SettingsRoute] = []
    @State private var showSetup = false
    @State private var showRemoveServer = false
    @State private var forgetTarget: PairedCard?

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                serverSection
                syncSection
                callsSection
                cleanupSection
                devicesSection
                diagnosticsSection
                versionSection
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .navigationDestination(for: SettingsRoute.self) { route in
                switch route {
                case .device(let serial):
                    DeviceInfoView(controller: controller, serial: serial, onGone: { path.removeAll() },
                                   openFirmware: { path.append(.firmware) })
                case .firmware:
                    FirmwareUpdateView(controller: controller)
                case .logs:
                    LogsView(store: controller.logStore, onCopy: { controller.copyLog() })
                }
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
            .setupConfirmation(controller: controller, active: !showSetup)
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
            Toggle("Automatic", isOn: Binding(get: { controller.autoSync },
                                              set: { controller.setAutoSync($0) }))
            if controller.autoPausedByStop {
                Text("Paused because you stopped the sync.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: calls and cleanup

    @ViewBuilder
    private var callsSection: some View {
        Section {
            Toggle("Record calls automatically", isOn: Binding(get: { controller.callSettings.enabled },
                                                                set: { controller.setCallEnabled($0) }))
            if controller.callSettings.enabled {
                Picker("Safety limit", selection: Binding(get: { controller.callSettings.hours },
                                                          set: { controller.setCallHours($0) })) {
                    ForEach(RecordingLimit.minHours...RecordingLimit.maxHours, id: \.self) { h in
                        Text("\(h) h").tag(h)
                    }
                }
                Toggle("Notify on start and end", isOn: Binding(get: { controller.callSettings.notify },
                                                                set: { controller.setCallNotify($0) }))
                Toggle("Keep running in background (experimental)",
                       isOn: Binding(get: { controller.callSettings.keepAlive },
                                     set: { controller.setCallKeepAlive($0) }))
                Text("Without this, the app may miss the end of a call and the safety limit becomes the fallback.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("Calls")
        } footer: {
            Text(controller.callSettings.enabled
                 ? "The app keeps the device connected and starts recording when a call connects. The app stops it at the safety limit; the device itself stops at 5 hours. Without \"Keep running in background\" the app may miss the end of a call, and the safety limit becomes the fallback. The experimental option plays silent audio and uses more battery."
                 : "When on, the device records phone calls and the app downloads them afterwards.")
        }
    }

    @ViewBuilder
    private var cleanupSection: some View {
        Section {
            Toggle("Delete from device after backup", isOn: Binding(get: { controller.cleanup.enabled },
                                                                    set: { controller.setCleanupEnabled($0) }))
            if controller.cleanup.enabled {
                Toggle("Wait until downloaded by a computer",
                       isOn: Binding(get: { controller.cleanup.requireConsumer },
                                     set: { controller.setCleanupRequireConsumer($0) }))
            }
        } header: {
            Text("Device cleanup")
        } footer: {
            Text("Recordings are deleted from the device only after the server has an exact copy.")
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
                        Text(controller.isReleased(card.serial) ? "SN \(card.serial) · Released" : "SN \(card.serial)")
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
                path.append(.device(card.serial))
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

    // MARK: diagnostics

    private var diagnosticsDisabled: Bool {
        return controller.diagnosticBusy || controller.running || controller.selectedCard == nil
            || controller.selectedReleased || controller.addPhase != nil
    }

    private var diagnosticsSection: some View {
        Section("Diagnostics") {
            NavigationLink(value: SettingsRoute.logs) {
                Label("Logs", systemImage: "doc.text")
            }
            Button("Start test recording") { controller.runDiagnostic(.startTest) }
                .disabled(diagnosticsDisabled)
            Button("Stop recording") { controller.runDiagnostic(.stop) }
                .disabled(diagnosticsDisabled)
            Button("Read record state") { controller.runDiagnostic(.readState) }
                .disabled(diagnosticsDisabled)
            Button("Read lock counters") { controller.runDiagnostic(.readLock) }
                .disabled(diagnosticsDisabled)
            if let d = controller.lockDiagnostics {
                lockRow("Locked", d.locked ? "yes" : "no")
                lockRow("Provisioned", d.provisioned ? "yes" : "no")
                lockRow("Allowed", "\(d.allowed)")
                lockRow("Would block", "\(d.wouldBlock)")
                lockRow("Dropped", "\(d.dropped)")
                lockRow("Total", "\(d.total)")
                lockRow("Blocked run", "\(d.blockedRun)")
                if let ps = controller.pairingState {
                    lockRow("Button presses", "\(ps.presses)")
                    lockRow("Pairing window", ps.windowOpen ? "open" : "closed")
                }
            } else if let note = controller.lockDiagnosticsNote {
                Text(note).font(.caption).foregroundColor(.secondary)
            }
            if controller.pairBusy {
                Text(CardLockStatus.pairInstruction).font(.caption)
                if let n = controller.pairPresses { lockRow("Button presses", CardLockStatus.pairProgress(n)) }
            }
            if controller.cardLock != .unlocked {
                Button("Pair this device") { controller.pairDevice() }
                    .disabled(controller.pairBusy || diagnosticsDisabled)
            }
            Text(CardLockStatus.ramNote)
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private func lockRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundColor(.secondary).monospacedDigit()
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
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
    var openFirmware: () -> Void = {}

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

    private func storageSection(_ snap: StorageSnapshot?, deleted: Int) -> some View {
        return Section("Storage") {
            if let snap = snap {
                storageRows(snap)
            }
            if deleted > 0 {
                Text("Deleted from device after backup: \(deleted) recording\(deleted == 1 ? "" : "s")")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }
    }

    private func storageRows(_ snap: StorageSnapshot) -> some View {
        let low = snap.info.isLow
        return VStack(alignment: .leading, spacing: 8) {
            Text(Fmt.storageFreeText(snap.info))
                .foregroundColor(low ? .orange : .primary)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.2))
                    Capsule()
                        .fill(low ? Color.orange : Color.blue)
                        .frame(width: geo.size.width * CGFloat(min(1, max(0, 1 - snap.info.freeFraction))))
                }
            }
            .frame(height: 6)
            .accessibilityHidden(true)
            Text("As of \(Fmt.relative(snap.at))")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Storage: \(Fmt.storageFreeText(snap.info)), as of \(Fmt.relative(snap.at))")
    }

    @ViewBuilder
    private func releaseSection(_ card: PairedCard) -> some View {
        let released = controller.isReleased(card.serial)
        Section {
            if released {
                Button(controller.isReleasing(card.serial) ? "Releasing…" : "Reconnect") {
                    controller.reconnectCard(card.serial)
                }
                .frame(minHeight: 44)
                .disabled(controller.isReleasing(card.serial))
            } else {
                Button("Release Device") {
                    controller.releaseCard(card.serial)
                }
                .frame(minHeight: 44)
            }
        } footer: {
            Text(released
                 ? "The app won't connect to this device until you reconnect it, so other apps can use it."
                 : "Disconnects this device from the app and stops any sync of it, so you can use it with something else. Nothing is deleted from the device.")
        }
    }

    @ViewBuilder
    private func firmwareStatusLine(_ card: PairedCard) -> some View {
        if card.serial == controller.selectedSerial {
            switch controller.firmwareStatus {
            case .available, .required:
                Button { openFirmware() } label: {
                    HStack(spacing: 4) {
                        Text("Update")
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                    }
                    .font(.subheadline)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityHint("Opens Device Update")
            case .upToDate:
                Text("Up to date")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            case .unknown:
                EmptyView()
            }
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
                    LabeledContent("Firmware") {
                        VStack(alignment: .trailing, spacing: 4) {
                            Text(FirmwareVersion(firmware)?.description ?? firmware)
                            firmwareStatusLine(card)
                        }
                    }
                }
                if let battery = meta?.battery {
                    LabeledContent("Battery") {
                        Text("\(battery)% last seen")
                            .accessibilityLabel("Battery at last connection: \(battery) percent")
                    }
                }
            }
            if meta?.storage != nil || (meta?.cleanupDeleted ?? 0) > 0 {
                storageSection(meta?.storage, deleted: meta?.cleanupDeleted ?? 0)
            }
            releaseSection(card)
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

struct LogsView: View {
    @ObservedObject var store: LogStore
    var onCopy: () -> Void

    @State private var copied = false
    @State private var atBottom = true

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(store.entries) { entry in
                    Text(entry.text)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 12))
                        .id(entry.id)
                        .onAppear { if entry.id == store.entries.last?.id { atBottom = true } }
                        .onDisappear { if entry.id == store.entries.last?.id { atBottom = false } }
                }
            }
            .listStyle(.plain)
            .overlay {
                if store.entries.isEmpty {
                    Text("No log lines yet")
                        .foregroundColor(.secondary)
                }
            }
            .onChange(of: store.entries.last?.id) { id in
                if atBottom, let id = id {
                    proxy.scrollTo(id, anchor: .bottom)
                }
            }
        }
        .navigationTitle("Logs")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    onCopy()
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy Log", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .disabled(store.isEmpty)
            }
        }
        .onAppear { store.setVisible(true) }
        .onDisappear { store.setVisible(false) }
    }
}
