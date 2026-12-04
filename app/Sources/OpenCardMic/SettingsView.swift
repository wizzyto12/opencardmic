import SwiftUI
import Combine

enum SettingsRoute: Hashable {
    case device(String)
    case logs
    case server
    case detection
    case firmware
    /// Logs and diagnostic sharing, one level below the root.
    case diagnostics
    /// The manual card colour override, one level below Device Info.
    case cardColor(String)
}

/// Everything the Settings root list shows. Compared as a whole so that sync, list and progress publishes of the
/// controller (many per second during a download) do not re-render the Form.
struct SettingsFacts: Equatable {
    var running: Bool
    var addPhaseActive: Bool
    var autoPausedByStop: Bool
    var autoSync: Bool
    var serverStatus: ServerStatus
    var serverConfig: ServerConfig?
    var selectedSerial: String?
    var pairedCards: [PairedCard]
    var released: Set<String>
    var cardMeta: [String: CardMeta]
    var firmwareBusy: Bool
    var runMode: RunMode?
    var hapticsRowVisible: Bool
    var hapticsEnabled: Bool
    var appHapticsEnabled: Bool
    var showHeartbeatNotice: Bool
    var shareLogs: Bool
    var lowBatteryAlerts: Bool
    var liveAudioEnabled: Bool
    var cleanup: String
    var callSettings: String
    var cardColors: CardColorStore

    @MainActor
    init(_ c: SyncController) {
        running = c.running
        addPhaseActive = c.addPhase != nil
        autoPausedByStop = c.autoPausedByStop
        autoSync = c.autoSync
        serverStatus = c.serverStatus
        serverConfig = c.serverConfig
        selectedSerial = c.selectedSerial
        pairedCards = c.pairedCards
        released = c.releasedSerials
        cardMeta = c.cardMeta
        firmwareBusy = c.firmwareBusy
        runMode = c.runMode
        hapticsRowVisible = c.hapticsRowVisible
        hapticsEnabled = c.hapticsEnabled
        appHapticsEnabled = c.appHapticsEnabled
        showHeartbeatNotice = c.showHeartbeatNotice
        shareLogs = c.shareLogs
        lowBatteryAlerts = c.lowBatteryAlerts
        liveAudioEnabled = c.liveAudioEnabled
        cleanup = "\(c.cleanup)"
        callSettings = "\(c.callSettings)"
        cardColors = c.cardColors
    }
}

/// Forwards a controller change to the Settings list only when one of `SettingsFacts` actually changed.
@MainActor
final class SettingsGate: ObservableObject {
    private var last: SettingsFacts
    private var token: AnyCancellable?

    init(_ controller: SyncController) {
        last = SettingsFacts(controller)
        token = controller.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak controller] _ in
                guard let self = self, let controller = controller else { return }
                let now = SettingsFacts(controller)
                if now != self.last {
                    self.last = now
                    self.objectWillChange.send()
                }
            }
    }
}

struct SettingsView: View {
    let controller: SyncController
    @StateObject private var gate: SettingsGate
    var onAddDevice: () -> Void
    /// Connect or change the server: the coordinator closes Settings and opens the one setup sheet.
    var onServerSetup: () -> Void

    init(controller: SyncController, onAddDevice: @escaping () -> Void, onServerSetup: @escaping () -> Void) {
        self.controller = controller
        self.onAddDevice = onAddDevice
        self.onServerSetup = onServerSetup
        _gate = StateObject(wrappedValue: SettingsGate(controller))
    }

    @Environment(\.dismiss) private var dismiss
    @State private var path: [SettingsRoute] = UIFixture.settingsPath
    @State private var forgetTarget: PairedCard?

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                devicesSection
                serverSection
                callsSection
                deviceFeaturesSection
                appHapticsSection
                recordingsSection
                diagnosticsSection
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .navigationDestination(for: SettingsRoute.self) { route in
                switch route {
                case .device(let serial):
                    DeviceInfoView(controller: controller, serial: serial, onGone: { path.removeAll() })
                case .detection:
                    DetectionView(controller: controller)
                case .server:
                    ServerDetailView(controller: controller, onChangeServer: onServerSetup, onRemoved: { path.removeAll() })
                case .logs:
                    LogsView(controller: controller)
                case .diagnostics:
                    DiagnosticsView(controller: controller)
                case .cardColor(let serial):
                    CardColorView(controller: controller, serial: serial)
                case .firmware:
                    FirmwareUpdateSheet(controller: controller, close: {
                        if path.last == .firmware { path.removeLast() }
                    })
                    .environment(\.sheetHost, .pushed)
                }
            }
            .forgetDeviceDialog(controller: controller, target: $forgetTarget, onForgotten: {})
        }
        // The native Form look stays; only the tint is the board's pale blue so links and values pass 4.5:1 on the grouped
        // rows (the system blue measured 3.82:1). Switches keep their system green.
        .tint(BoardColor.link)
        .toggleStyle(SwitchToggleStyle(tint: .green))
        .environment(\.settingsSheetDismiss, { dismiss() })
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    // MARK: server

    @ViewBuilder
    private var serverSection: some View {
        Section("Server") {
            if let cfg = controller.serverConfig {
                NavigationLink(value: SettingsRoute.server) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cfg.name)
                        ServerStatusLabel(status: controller.serverStatus)
                    }
                    .accessibilityElement(children: .combine)
                }
            } else {
                Text("No server connected")
                    .foregroundColor(.secondary)
                Button("Connect Server") { onServerSetup() }
            }
        }
    }

    // MARK: calls, device features, storage

    @ViewBuilder
    private var callsSection: some View {
        Section {
            Toggle(isOn: Binding(get: { controller.callSettings.enabled },
                                 set: { controller.setCallEnabled($0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Record calls automatically")
                    Text(Copy.Calls.settingsFooter)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            if controller.callSettings.enabled {
                NavigationLink(value: SettingsRoute.detection) {
                    LabeledContent(Copy.Detection.row, value: controller.callSettings.method.title)
                }
                if controller.showHeartbeatNotice {
                    Label(Copy.Detection.heartbeatDeclined, systemImage: "exclamationmark.triangle")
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
        }
    }

    private var appHapticsSection: some View {
        Section {
            Toggle(Copy.Haptics.appToggle, isOn: Binding(get: { controller.appHapticsEnabled },
                                                         set: { controller.setAppHapticsEnabled($0) }))
        } footer: {
            Text(Copy.Haptics.appFooter)
        }
    }

    /// The toggles that need a device, in the board's order.
    @ViewBuilder
    private var deviceFeaturesSection: some View {
        let hasDevice = controller.selectedSerial != nil
        if hasDevice || controller.hapticsRowVisible {
            Section("Device") {
                if controller.hapticsRowVisible {
                    Toggle(Copy.Haptics.toggle, isOn: Binding(get: { controller.hapticsEnabled },
                                                              set: { controller.setHapticsEnabled($0) }))
                }
                if hasDevice {
                    Toggle(Copy.LowBattery.toggle, isOn: Binding(get: { controller.lowBatteryAlerts },
                                                                 set: { controller.setLowBatteryAlerts($0) }))
                    Toggle(isOn: Binding(get: { controller.liveAudioEnabled },
                                         set: { controller.setLiveAudioEnabled($0) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Copy.Live.toggle)
                            Text(Copy.Live.footer)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
    }

    /// Automatic sync and the device cleanup: what happens to the recordings.
    private var recordingsSection: some View {
        Section {
            Toggle("Automatic sync", isOn: Binding(get: { controller.autoSync },
                                                   set: { controller.setAutoSync($0) }))
            Toggle("Delete from device after backup", isOn: Binding(get: { controller.cleanup.enabled },
                                                                    set: { controller.setCleanupEnabled($0) }))
        } header: {
            Text("Recordings")
        } footer: {
            if controller.autoPausedByStop {
                Text("Paused because you stopped the sync.")
            }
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
            Button("Add Device") { onAddDevice() }
            .disabled(controller.running || controller.addPhase != nil)
        }
    }

    /// Board row: name over "70% · Charging", chevron. With one device the whole row opens its info; with several the
    /// row selects (checkmark) and the info button opens the details, so selecting never switches by accident.
    @ViewBuilder
    private func deviceRow(_ card: PairedCard) -> some View {
        let selected = card.serial == controller.selectedSerial
        let meta = controller.cardMeta[card.serial]
        let indicator = meta?.battery == nil ? nil
            : ChargeIndicator.make(charging: meta?.charging, usb: meta?.usb, at: meta?.batteryAt, now: Date())
        let subtitle = DeviceRowText.subtitle(released: controller.isReleased(card.serial), battery: meta?.battery,
                                              indicator: indicator)
        let text = VStack(alignment: .leading, spacing: 2) {
            Text(card.name)
                .foregroundColor(.primary)
            Text(subtitle)
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.leading)
        }
        if controller.pairedCards.count == 1 {
            NavigationLink(value: SettingsRoute.device(card.serial)) {
                text
                    .accessibilityElement(children: .combine)
            }
        } else {
            HStack(spacing: 8) {
                Button {
                    controller.selectCard(card.serial)
                } label: {
                    HStack(spacing: 12) {
                        text
                        Spacer(minLength: 4)
                        if selected {
                            Image(systemName: "checkmark")
                                .foregroundColor(.accentColor)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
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
                        .imageScale(.large)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Device info for \(card.name)")
            }
        }
    }

    // MARK: diagnostics

    private var diagnosticsSection: some View {
        Section {
            NavigationLink("Diagnostics", value: SettingsRoute.diagnostics)
        }
    }
}

/// Logs and sharing diagnostic logs, one level below the Settings root.
struct DiagnosticsView: View {
    @ObservedObject var controller: SyncController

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

    var body: some View {
        Form {
            Section {
                NavigationLink("Logs", value: SettingsRoute.logs)
                Toggle(Copy.Diagnostics.shareToggle, isOn: Binding(get: { controller.shareLogs },
                                                                    set: { controller.setShareLogs($0) }))
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(Copy.Diagnostics.shareFooter)
                    if let text = versionText { Text(text) }
                }
            }
        }
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .settingsDetailDone()
    }
}

/// The manual card colour override: Automatic (the detected colour, or neutral) or one of the finishes.
struct CardColorView: View {
    @ObservedObject var controller: SyncController
    var serial: String

    var body: some View {
        Form {
            Section {
                Picker("Color", selection: Binding(get: { controller.cardColors.chosen[serial] },
                                                   set: { controller.setCardColorChoice(serial: serial, color: $0) })) {
                    Text(CardColorLabel.automatic(detected: controller.cardColors.detected[serial])).tag(CardColor?.none)
                    ForEach(CardColor.allCases, id: \.self) { Text($0.title).tag(CardColor?.some($0)) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        }
        .navigationTitle("Color")
        .navigationBarTitleDisplayMode(.inline)
        .settingsDetailDone()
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
                Text("Checking server…").font(.subheadline).foregroundColor(.secondary)
            }
        case .ok:
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text("Connected").font(.subheadline).foregroundColor(.secondary)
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
    var onChangeServer: () -> Void
    var onRemoved: () -> Void

    @State private var showRemove = false

    var body: some View {
        if let cfg = controller.serverConfig {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(cfg.name)
                            .boardFont(17, .semibold, relativeTo: .body)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        ServerStatusLabel(status: controller.serverStatus)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 0, trailing: 16))
                    DisclosureGroup {
                        Text(cfg.url)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } label: {
                        Text(Copy.Server.fullAddress)
                            .boardFont(13, relativeTo: .footnote)
                            .foregroundColor(BoardColor.link)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                }
                Section {
                    if controller.serverStatus == .unreachable {
                        Button("Retry") { controller.recheckServer() }
                            .disabled(controller.running)
                    }
                    Button("Change Server") { onChangeServer() }
                        .disabled(controller.running)
                }
                Section {
                    Button("Remove Server", role: .destructive) { showRemove = true }
                        .foregroundColor(BoardColor.destructive)
                        .disabled(controller.running)
                } footer: {
                    Text("Your recordings stay on the server.")
                }
            }
            .navigationTitle("Server")
            .navigationBarTitleDisplayMode(.inline)
            .settingsDetailDone()
            .confirmationDialog("Remove Server?", isPresented: $showRemove, titleVisibility: .visible) {
                Button("Remove", role: .destructive) { controller.clearServer() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(cfg.name)
            }
        } else {
            Color.clear
                .onAppear { onRemoved() }
        }
    }
}

/// The top of Device Info: tilted coloured card art 44 pt tall, the name at 18 pt bold and one quiet status line.
struct DeviceInfoHeading: View {
    var name: String
    var color: CardColor?
    var subtitle: String

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            CardArt(color: color, height: 44, tilted: true)
            VStack(alignment: .leading, spacing: 4) {
                Text(name)
                    .boardFont(18, .bold, relativeTo: .headline)
                    .fixedSize(horizontal: false, vertical: true)
                Text(subtitle)
                    .boardFont(13, relativeTo: .footnote)
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// The sheet's Done on detail screens, as on the board (the root has its own).
private struct SettingsDetailDone: ViewModifier {
    @Environment(\.settingsSheetDismiss) private var dismissSheet
    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismissSheet() } }
        }
    }
}

/// Closes the whole Settings sheet. (`dismiss` inside a pushed screen would only pop it.)
private struct SettingsSheetDismissKey: EnvironmentKey { static let defaultValue: () -> Void = {} }

extension EnvironmentValues {
    var settingsSheetDismiss: () -> Void {
        get { self[SettingsSheetDismissKey.self] }
        set { self[SettingsSheetDismissKey.self] = newValue }
    }
}

extension View {
    func settingsDetailDone() -> some View { modifier(SettingsDetailDone()) }
}

struct DeviceInfoView: View {
    @ObservedObject var controller: SyncController
    var serial: String
    var onGone: () -> Void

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
                Text("Deleted after backup: \(deleted) recording\(deleted == 1 ? "" : "s")")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }
    }

    /// The free/total text and the used fraction as one row; the text carries the value, the bar only shows it.
    private func storageRows(_ snap: StorageSnapshot) -> some View {
        let low = snap.info.isLow
        let used = min(1, max(0, 1 - snap.info.freeFraction))
        return VStack(alignment: .leading, spacing: 12) {
            Text(Fmt.storageFreeText(snap.info))
                .foregroundColor(low ? .orange : .primary)
            BoardProgressBar(value: used, fill: low ? .orange : BoardColor.link)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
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
                .disabled(controller.isReleasing(card.serial))
            } else {
                Button("Release Device") {
                    controller.releaseCard(card.serial)
                }
            }
        } footer: {
            Text(released
                 ? "Other apps can use this device until you reconnect."
                 : "Stops sync so other apps can use the device, without deleting recordings.")
        }
    }

    /// Firmware section: the installed version, then the action that follows the check.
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
                if selected, !controller.firmwareChecking {
                    if controller.firmwareCheckFailed {
                        Text(Copy.DeviceInfo.checkFailed)
                    } else if controller.firmwareStatus == .upToDate {
                        Text(Copy.DeviceInfo.upToDate)
                    }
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
            .accessibilityElement(children: .combine)
        } else if controller.firmwareCheckFailed {
            Button(Copy.DeviceInfo.tryAgain) { controller.checkFirmware(.explicit) }
        } else {
            switch controller.firmwareStatus {
            case .available, .required:
                NavigationLink(value: SettingsRoute.firmware) {
                    Text(controller.firmwareStatus.isRequired ? Copy.DeviceInfo.updateRequired : Copy.DeviceInfo.updateAvailable)
                }
            default:
                Button(Copy.DeviceInfo.checkForUpdates) { controller.checkFirmware(.explicit) }
            }
        }
    }

    /// The selected device's version only when it is trusted (never the stale pre-update one); others as cached.
    private func shownFirmware(_ card: PairedCard, meta: CardMeta?) -> String? {
        if card.serial == controller.selectedSerial { return controller.firmwareVersion?.description }
        guard let f = meta?.firmware, !f.isEmpty else { return nil }
        return FirmwareVersion(f)?.description ?? f
    }

    private func colorValue(_ serial: String) -> String {
        if let chosen = controller.cardColors.chosen[serial] { return chosen.title }
        return CardColorLabel.automatic(detected: controller.cardColors.detected[serial])
    }

    private func headingSubtitle(_ card: PairedCard) -> String {
        if controller.isReleased(card.serial) { return "Released" }
        if card.serial == controller.selectedSerial, controller.accessLimited { return "Pairing needed" }
        return "Paired with this iPhone"
    }

    private func form(_ card: PairedCard) -> some View {
        let meta = controller.cardMeta[serial]
        return Form {
            Section {
                DeviceInfoHeading(name: card.name, color: controller.cardColors.effective(card.serial),
                                  subtitle: headingSubtitle(card))
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 0, trailing: 16))
            }
            Section {
                LabeledContent("Name", value: card.name)
                LabeledContent("Serial Number") {
                    Text(card.serial)
                        .textSelection(.enabled)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let battery = meta?.battery {
                    let indicator = ChargeIndicator.make(charging: meta?.charging, usb: meta?.usb, at: meta?.batteryAt, now: Date())
                    LabeledContent("Battery") {
                        BatteryReadout(battery: battery, indicator: indicator)
                    }
                }
                NavigationLink(value: SettingsRoute.cardColor(card.serial)) {
                    LabeledContent("Color", value: colorValue(card.serial))
                }
            }
            firmwareSection(card, meta: meta)
            if meta?.storage != nil || (meta?.cleanupDeleted ?? 0) > 0 {
                storageSection(meta?.storage, deleted: meta?.cleanupDeleted ?? 0)
            }
            if card.serial == controller.selectedSerial, controller.findAvailable || controller.findActive {
                Section {
                    Button(controller.findActive ? Copy.DeviceInfo.findStop : Copy.DeviceInfo.find) { controller.toggleFind() }
                } footer: {
                    Text(Copy.DeviceInfo.findFooter)
                }
            }
            if card.serial == controller.selectedSerial, controller.restartSupported {
                Section {
                    Button(Copy.Restart.button) { confirmRestart = true }
                        .disabled(!controller.restartAllowedNow)
                }
            }
            releaseSection(card)
            Section {
                Button("Forget This Device", role: .destructive) {
                    forgetTarget = card
                }
                .foregroundColor(BoardColor.destructive)
                .disabled(!controller.canForget(card.serial))
            }
        }
        .navigationTitle("Device Info")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if card.serial == controller.selectedSerial { controller.checkFirmware(.appeared) } }
        .onDisappear { controller.stopFind() }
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
    @ObservedObject var controller: SyncController
    @ObservedObject private var store: LogStore

    @State private var copied = false
    @State private var atBottom = true

    init(controller: SyncController) {
        self.controller = controller
        self.store = controller.logStore
    }

    /// The same guards the debug actions always had: nothing runs while busy, locked, released or without a device.
    private var diagnosticsDisabled: Bool {
        return controller.diagnosticBusy || controller.running || controller.selectedCard == nil
            || controller.selectedReleased || controller.addPhase != nil || controller.accessLimited
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(store.entries) { entry in
                    Text(entry.text)
                        .font(.caption.monospaced())
                        .foregroundColor(BoardColor.secondaryText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 1, leading: 15, bottom: 1, trailing: 15))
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
        .settingsDetailDone()
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Button {
                    store.copy {
                        copied = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            copied = false
                        }
                    }
                } label: {
                    Text(store.isCopying ? "Copying…" : (copied ? "Copied" : "Copy Log"))
                }
                .disabled(store.isEmpty || store.isCopying)
                Spacer()
                Menu {
                    Button("Start test recording") { controller.runDiagnostic(.startTest) }
                        .disabled(diagnosticsDisabled)
                    Button("Stop recording") { controller.runDiagnostic(.stop) }
                        .disabled(diagnosticsDisabled)
                    Button("Read record state") { controller.runDiagnostic(.readState) }
                        .disabled(diagnosticsDisabled)
                    Toggle("Extend wake", isOn: Binding(get: { controller.extendWake },
                                                        set: { controller.setExtendWake($0) }))
                    Button(Copy.Diagnostics.sendNow) { controller.sendLogsNow() }
                        .disabled(controller.serverConfig == nil)
                } label: {
                    Text("Diagnostics")
                }
            }
        }
        .onAppear { store.setVisible(true) }
        .onDisappear { store.setVisible(false) }
    }
}

/// Choose how calls are detected while the app is in the background. Unavailable methods are shown but disabled, with the
/// reason; the method differences (battery, reliability) are the one explanation that stays.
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
                Picker(Copy.Detection.row, selection: Binding(get: { controller.callSettings.method },
                                                              set: { controller.setCallMethod($0) })) {
                    ForEach(CallDetectionMethod.allCases, id: \.self) { method in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(method.title)
                                .foregroundColor(available(method) ? .primary : .secondary)
                            Text(reason(method) ?? method.footer)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                        .tag(method)
                        .disabled(!available(method))
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            if controller.showHeartbeatNotice {
                Section {
                    Label(Copy.Detection.heartbeatDeclined, systemImage: "exclamationmark.triangle")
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
                }
            }
        }
        .navigationTitle(Copy.Detection.row)
        .navigationBarTitleDisplayMode(.inline)
        .settingsDetailDone()
    }
}
