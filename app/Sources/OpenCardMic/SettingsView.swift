import SwiftUI

enum SettingsRoute: Hashable {
    case device(String)
    case logs
    case server
    case detection
}

struct SettingsView: View {
    @ObservedObject var controller: SyncController
    var onAddDevice: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var path: [SettingsRoute] = []
    @State private var showSetup = false
    @State private var showFirmware = false
    @State private var forgetTarget: PairedCard?

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                serverSection
                devicesSection
                syncSection
                callsSection
                cleanupSection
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
                                   openFirmware: { showFirmware = true })
                case .detection:
                    DetectionView(controller: controller)
                case .server:
                    ServerDetailView(controller: controller, showSetup: $showSetup, onRemoved: { path.removeAll() })
                case .logs:
                    LogsView(store: controller.logStore, onCopy: { controller.copyLog() })
                }
            }
            .sheet(isPresented: $showSetup) {
                ServerSetupView(controller: controller, close: { showSetup = false })
            }
            .sheet(isPresented: $showFirmware) {
                FirmwareUpdateSheet(controller: controller, close: { showFirmware = false })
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
                NavigationLink(value: SettingsRoute.server) {
                    HStack(spacing: 12) {
                        Image(systemName: "server.rack")
                            .font(.title3)
                            .foregroundColor(.secondary)
                            .frame(width: 34)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(cfg.name)
                                .font(.headline)
                            ServerStatusLabel(status: controller.serverStatus)
                        }
                    }
                    .frame(minHeight: 44, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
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
                NavigationLink(value: SettingsRoute.detection) {
                    LabeledContent(Copy.Detection.row, value: controller.callSettings.method.title)
                        .frame(minHeight: 44)
                }
                if controller.showHeartbeatNotice {
                    Text(Copy.Detection.heartbeatDeclined)
                        .font(.footnote)
                        .foregroundColor(.orange)
                }
                Picker("Safety limit", selection: Binding(get: { controller.callSettings.hours },
                                                          set: { controller.setCallHours($0) })) {
                    ForEach(RecordingLimit.minHours...RecordingLimit.maxHours, id: \.self) { h in
                        Text("\(h) h").tag(h)
                    }
                }
                Toggle("Notify on start and end", isOn: Binding(get: { controller.callSettings.notify },
                                                                set: { controller.setCallNotify($0) }))
            }
        } header: {
            Text("Calls")
        } footer: {
            Text(Copy.Calls.settingsFooter)
        }
        if controller.selectedSerial != nil {
            Section {
                Toggle(Copy.Live.toggle, isOn: Binding(get: { controller.liveAudioEnabled },
                                                       set: { controller.setLiveAudioEnabled($0) }))
            } footer: {
                Text(Copy.Live.footer)
            }
        }
        if controller.selectedSerial != nil {
            Section {
                Toggle(Copy.LowBattery.toggle, isOn: Binding(get: { controller.lowBatteryAlerts },
                                                             set: { controller.setLowBatteryAlerts($0) }))
            } footer: {
                Text(Copy.LowBattery.footer)
            }
        }
        if controller.hapticsRowVisible {
            Section {
                Toggle(Copy.Haptics.toggle, isOn: Binding(get: { controller.hapticsEnabled },
                                                          set: { controller.setHapticsEnabled($0) }))
            } footer: {
                Text(Copy.Haptics.footer)
            }
        }
    }

    @ViewBuilder
    private var cleanupSection: some View {
        Section {
            Toggle("Delete from device after backup", isOn: Binding(get: { controller.cleanup.enabled },
                                                                    set: { controller.setCleanupEnabled($0) }))
        } header: {
            Text("Device cleanup")
        } footer: {
            Text("Deletes recordings only after backup to the server.")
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

    private func deviceRow(_ card: PairedCard) -> some View {
        let selected = card.serial == controller.selectedSerial
        let subtitle = DeviceRowText.subtitle(released: controller.isReleased(card.serial),
                                              battery: controller.cardMeta[card.serial]?.battery)
        return HStack(spacing: 8) {
            Button {
                controller.selectCard(card.serial)
            } label: {
                HStack(spacing: 12) {
                    DeviceGlyph(width: 34, height: 26)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(card.name)
                            .font(.headline)
                            .foregroundColor(.primary)
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.leading)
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
            .accessibilityLabel(card.name)
            .accessibilityValue(subtitle)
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
            Toggle("Extend wake", isOn: Binding(get: { controller.extendWake }, set: { controller.setExtendWake($0) }))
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

struct ServerDetailView: View {
    @ObservedObject var controller: SyncController
    @Binding var showSetup: Bool
    var onRemoved: () -> Void

    @State private var showRemove = false

    var body: some View {
        if let cfg = controller.serverConfig {
            Form {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "server.rack")
                            .font(.title3)
                            .foregroundColor(.secondary)
                            .frame(width: 34)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(cfg.name).font(.headline)
                            ServerStatusLabel(status: controller.serverStatus)
                        }
                    }
                    .frame(minHeight: 44, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    LabeledContent("Server address") {
                        Text(cfg.url)
                            .textSelection(.enabled)
                            .multilineTextAlignment(.trailing)
                    }
                }
                Section {
                    if controller.serverStatus == .unreachable {
                        Button("Retry") { controller.recheckServer() }
                            .frame(minHeight: 44)
                            .disabled(controller.running)
                    }
                    Button("Change Server") { showSetup = true }
                        .frame(minHeight: 44)
                        .disabled(controller.running)
                }
                Section {
                    Button("Remove Server", role: .destructive) { showRemove = true }
                        .frame(minHeight: 44)
                        .disabled(controller.running)
                } footer: {
                    Text("Removes this server from the app. Your recordings stay on the server.")
                }
            }
            .navigationTitle("Server")
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog("Remove Server?", isPresented: $showRemove, titleVisibility: .visible) {
                Button("Remove", role: .destructive) { controller.clearServer() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("\(cfg.name)\n\(cfg.url)")
            }
        } else {
            Color.clear
                .onAppear { onRemoved() }
        }
    }
}

struct DeviceInfoView: View {
    @ObservedObject var controller: SyncController
    var serial: String
    var onGone: () -> Void
    var openFirmware: () -> Void = {}

    @State private var forgetTarget: PairedCard?
    @State private var confirmRestart = false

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
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Storage: \(Fmt.storageFreeText(snap.info))")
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

    /// Firmware section: the installed version, then one full-width action that follows the check.
    @ViewBuilder
    private func firmwareSection(_ card: PairedCard, meta: CardMeta?) -> some View {
        let version = shownFirmware(card, meta: meta)
        let selected = card.serial == controller.selectedSerial
        if version != nil || selected {
            Section {
                LabeledContent(Copy.DeviceInfo.version) { Text(version ?? "—") }
                if selected { firmwareAction }
            } header: {
                Text(Copy.DeviceInfo.firmwareHeader)
            } footer: {
                if selected, !controller.firmwareChecking, !controller.firmwareCheckFailed,
                   controller.firmwareStatus == .upToDate {
                    Text(Copy.DeviceInfo.upToDate)
                }
            }
        }
    }

    @ViewBuilder
    private var firmwareAction: some View {
        if controller.firmwareChecking {
            HStack(spacing: 8) {
                ProgressView()
                Text(Copy.DeviceInfo.checking).foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .accessibilityElement(children: .combine)
        } else if controller.firmwareCheckFailed {
            VStack(spacing: 4) {
                Text(Copy.DeviceInfo.checkFailed).font(.subheadline).foregroundColor(.secondary)
                Button(Copy.DeviceInfo.tryAgain) { controller.checkFirmware(.explicit) }
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        } else {
            switch controller.firmwareStatus {
            case .available, .required:
                Button { openFirmware() } label: {
                    Text(controller.firmwareStatus.isRequired ? Copy.DeviceInfo.updateRequired : Copy.DeviceInfo.updateAvailable)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .accessibilityHint("Opens Device Update")
            default:
                Button { controller.checkFirmware(.explicit) } label: {
                    Text(Copy.DeviceInfo.checkForUpdates).frame(maxWidth: .infinity, minHeight: 44)
                }
            }
        }
    }

    /// The selected device's version only when it is trusted (never the stale pre-update one); others as cached.
    private func shownFirmware(_ card: PairedCard, meta: CardMeta?) -> String? {
        if card.serial == controller.selectedSerial { return controller.firmwareVersion?.description }
        guard let f = meta?.firmware, !f.isEmpty else { return nil }
        return FirmwareVersion(f)?.description ?? f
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
                if let battery = meta?.battery {
                    let indicator = ChargeIndicator.make(charging: meta?.charging, usb: meta?.usb, at: meta?.batteryAt, now: Date())
                    LabeledContent("Battery") {
                        Text(indicator.map { "\(battery)% · \($0.text)" } ?? "\(battery)%")
                            .accessibilityLabel("Battery \(battery) percent\(indicator.map { ", " + $0.text.lowercased() } ?? "")")
                    }
                }
            }
            firmwareSection(card, meta: meta)
            if meta?.storage != nil || (meta?.cleanupDeleted ?? 0) > 0 {
                storageSection(meta?.storage, deleted: meta?.cleanupDeleted ?? 0)
            }
            if card.serial == controller.selectedSerial, controller.restartSupported {
                Section {
                    Button(Copy.Restart.button) { confirmRestart = true }
                        .frame(minHeight: 44)
                        .disabled(!controller.restartAllowedNow)
                } footer: {
                    Text(Copy.Restart.rowFooter)
                }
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
        .onAppear { if card.serial == controller.selectedSerial { controller.checkFirmware(.appeared) } }
        .forgetDeviceDialog(controller: controller, target: $forgetTarget, onForgotten: onGone)
        .confirmationDialog(Copy.Restart.confirmTitle, isPresented: $confirmRestart, titleVisibility: .visible) {
            Button(Copy.Restart.button, role: .destructive) { controller.confirmRestart() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(Copy.Restart.confirmMessage)
        }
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


/// Choose how calls are detected while the app is in the background. One checkmark list; unavailable methods are shown
/// but disabled, with the reason.
struct DetectionView: View {
    @ObservedObject var controller: SyncController

    private func available(_ m: CallDetectionMethod) -> Bool {
        switch m {
        case .backgroundAudio: return true
        case .deviceHeartbeat: return controller.heartbeatOffered
        case .ancs: return false
        }
    }

    private func reason(_ m: CallDetectionMethod) -> String? {
        switch m {
        case .backgroundAudio: return nil
        case .deviceHeartbeat: return controller.heartbeatOffered ? nil : Copy.Detection.needsFirmware
        case .ancs: return Copy.Detection.comingLater
        }
    }

    var body: some View {
        Form {
            Section {
                ForEach(CallDetectionMethod.allCases, id: \.self) { method in
                    let selected = controller.callSettings.method == method
                    Button {
                        controller.setCallMethod(method)
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(method.title).foregroundColor(available(method) ? .primary : .secondary)
                                Text(reason(method) ?? method.footer)
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: 4)
                            if selected {
                                Image(systemName: "checkmark").foregroundColor(.blue).accessibilityHidden(true)
                            }
                        }
                        .frame(minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!available(method))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            if controller.showHeartbeatNotice {
                Section {
                    Text(Copy.Detection.heartbeatDeclined)
                        .font(.footnote)
                        .foregroundColor(.orange)
                }
            }
            if controller.callSettings.method == .deviceHeartbeat {
                Section {
                    Stepper(value: Binding(get: { controller.callSettings.heartbeatSeconds },
                                           set: { controller.setHeartbeatSeconds($0) }),
                            in: HeartbeatInterval.range, step: 1) {
                        LabeledContent(Copy.Detection.interval, value: HeartbeatInterval.label(controller.callSettings.heartbeatSeconds))
                    }
                    .frame(minHeight: 44)
                }
            }
        }
        .navigationTitle(Copy.Detection.row)
        .navigationBarTitleDisplayMode(.inline)
    }
}
