import SwiftUI

struct HomeView: View {
    @ObservedObject var controller: SyncController
    var openSetup: () -> Void
    var openFirmware: () -> Void = {}
    @State private var player = InlinePlayer()

    var body: some View {
        Group {
            if controller.accessLimited {
                LimitedHomeView(controller: controller)
            } else {
                List {
                    bannerSection
                    primarySection
                    recordingsSection
                }
                .listStyle(.insetGrouped)
                .modifier(RecordingsRefresh(enabled: controller.serverConfig != nil) {
                    controller.checkFirmware(.explicit)
                    await controller.refreshServerListAndWait()
                })
                .onAppear { player.keepAliveRunning = { controller.silentAudio.isRunning } }
            }
        }
    }

    @ViewBuilder
    private var bannerSection: some View {
        if let kind = HomeLogic.banner(status: controller.serverStatus,
                                       pending: controller.pendingUploadCount,
                                       running: controller.running) {
            Section {
                ServerBanner(kind: kind, controller: controller, openSetup: openSetup)
            }
        }
    }

    private var primarySection: some View {
        Section {
            primaryContent
        }
    }

    @ViewBuilder
    private var primaryContent: some View {
        if controller.running && controller.addPhase == nil {
            HeroView(controller: controller, model: controller.transferModel, openFirmware: openFirmware)
        } else {
            stateContent
        }
    }

    @ViewBuilder
    private var stateContent: some View {
        switch controller.homeState {
        case .idle, .syncing:
            HeroView(controller: controller, model: controller.transferModel, openFirmware: openFirmware)
        case .released(let name):
            RecoveryTile(icon: .device,
                         title: "\(name) is released",
                         line: HomeLogic.releasedLine) {
                if let serial = controller.selectedSerial {
                    Button("Reconnect") { controller.reconnectCard(serial) }
                }
            }
        case .noCard:
            RecoveryTile(icon: .device, title: "No device added", line: nil) {
                Button { controller.startAddCard() } label: {
                    Label("Add Device", systemImage: "plus")
                }
            }
        case .adding(let phase):
            AddingTile(controller: controller, phase: phase)
        case .bluetoothOff:
            RecoveryTile(icon: .symbol("antenna.radiowaves.left.and.right.slash"),
                         title: "Bluetooth is off",
                         line: "Turn it on in Settings → Bluetooth.") {
                Button("Settings") { controller.openAppSettings() }
            }
        case .bluetoothDenied:
            if controller.bluetoothRestricted {
                RecoveryTile(icon: .symbol("lock"), title: "Bluetooth access is restricted", line: nil) {
                    EmptyView()
                }
            } else {
                RecoveryTile(icon: .symbol("lock"), title: "Bluetooth access is off", line: nil) {
                    Button("Allow in Settings") { controller.openAppSettings() }
                }
            }
        case .bluetoothUnsupported:
            RecoveryTile(icon: .symbol("antenna.radiowaves.left.and.right.slash"),
                         title: "Bluetooth isn't supported",
                         line: nil) {
                EmptyView()
            }
        case .preparing:
            RecoveryTile(icon: .spinner, title: "Preparing Bluetooth…", line: nil) {
                EmptyView()
            }
        case .cardMissing(let name):
            RecoveryTile(icon: .device,
                         title: "\(name) isn't nearby",
                         line: "Another device may be connected to it.") {
                Button("Search Again") { controller.syncNow() }
                    .disabled(controller.running || controller.addPhase != nil)
            }
        }
    }

    private var recordingsSection: some View {
        let rows = controller.listRows
        let configured = controller.serverConfig != nil
        let status = controller.serverList
        let note = HomeLogic.serverListNote(status, configured: configured, now: Date())
        let footer = HomeLogic.listFooter(status, configured: configured, rowCount: rows.count, noteShown: note != nil)
        let freshness = HomeLogic.freshness(status, configured: configured)
        let checkedAt = controller.deviceCheckedAt
        return Section {
            if let note = note {
                ServerNoteRow(note: note) { controller.refreshServerList() }
            }
            ForEach(rows) { row in
                RecordingRowView(row: row,
                                 player: player,
                                 config: controller.serverConfig,
                                 deviceCheckedAt: checkedAt,
                                 freshness: freshness,
                                 progress: controller.transferModel)
                    .onAppear {
                        guard let index = rows.firstIndex(where: { $0.id == row.id }),
                              HomeLogic.shouldLoadMore(index: index, count: rows.count, status) else { return }
                        controller.loadMoreServerRecordings()
                    }
            }
            if footer != .none {
                ListFooterRow(footer: footer,
                              retryFirst: { controller.refreshServerList() },
                              retryMore: { controller.loadMoreServerRecordings(retry: true) })
            }
        } header: {
            RecordingsHeader(rows: rows,
                             deviceCheckedAt: checkedAt,
                             refresh: configured ? { controller.refreshServerList() } : nil)
        }
    }
}

private struct RecordingsRefresh: ViewModifier {
    var enabled: Bool
    var action: () async -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.refreshable { await action() }
        } else {
            content
        }
    }
}

struct ServerNoteRow: View {
    var note: ServerListNote
    var retry: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(note.text)
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if note.retry {
                Button("Retry", action: retry)
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Retry loading server recordings")
            }
        }
    }
}

struct ListFooterRow: View {
    var footer: ListFooter
    var retryFirst: () -> Void
    var retryMore: () -> Void

    var body: some View {
        switch footer {
        case .none:
            EmptyView()
        case .loadingServer:
            loading("Loading server recordings…")
        case .loadingMore:
            loading("Loading more recordings…")
        case .serverFailed:
            failure("Couldn't load server recordings.", action: retryFirst, label: "Retry loading server recordings")
        case .moreFailed:
            failure("Couldn't load more recordings.", action: retryMore, label: "Retry loading more recordings")
        case .empty:
            VStack(alignment: .leading, spacing: 2) {
                Text("No recordings yet")
                Text("Record on your device, then tap Sync Now.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }

    private func loading(_ text: String) -> some View {
        HStack(spacing: 10) {
            ProgressView()
            Text(text)
                .foregroundColor(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func failure(_ text: String, action: @escaping () -> Void, label: String) -> some View {
        HStack(spacing: 8) {
            Text(text)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Retry", action: action)
                .buttonStyle(.borderless)
                .accessibilityLabel(label)
        }
    }
}

struct RecordingsHeader: View {
    var rows: [UnifiedRow]
    var deviceCheckedAt: Date?
    var refresh: (() -> Void)?

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 60)) { context in
            VStack(alignment: .leading, spacing: 6) {
                titleBlock(now: context.date)
                if !rows.isEmpty {
                    LocationLegend()
                }
            }
        }
    }

    @ViewBuilder
    private func titleBlock(now: Date) -> some View {
        let block = VStack(alignment: .leading, spacing: 2) {
            Text(HomeLogic.recordingsTitle)
            if let caption = HomeLogic.deviceCheckedCaption(rows: rows, checkedAt: deviceCheckedAt, now: now) {
                Text(caption).font(.caption).textCase(nil)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        if let refresh = refresh {
            block.accessibilityAction(named: "Refresh recordings") { refresh() }
        } else {
            block
        }
    }
}

struct LocationLegend: View {
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                vertical
            } else {
                ViewThatFits(in: .horizontal) {
                    horizontal
                    vertical
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(HomeLogic.legendAccessibility)
    }

    private var horizontal: some View {
        HStack(spacing: 14) {
            item(.device, "Device")
            item(.phone, "iPhone")
            item(.server, "Server")
        }
    }

    private var vertical: some View {
        VStack(alignment: .leading, spacing: 6) {
            item(.device, "Device")
            item(.phone, "iPhone")
            item(.server, "Server")
        }
    }

    private func item(_ kind: LocationKind, _ label: String) -> some View {
        HStack(spacing: 5) {
            LocationGlyph(kind: kind, legend: true)
            Text(label)
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .fixedSize()
    }
}

enum LocationKind {
    case device
    case phone
    case server
}

struct LocationGlyph: View {
    let kind: LocationKind
    let legend: Bool
    @ScaledMetric(relativeTo: .caption) private var scale: CGFloat = 1

    init(kind: LocationKind, legend: Bool = false) {
        self.kind = kind
        self.legend = legend
    }

    private var cell: CGSize {
        return legend ? CGSize(width: 15, height: 17) : CGSize(width: 18, height: 20)
    }

    var body: some View {
        glyph
            .frame(width: cell.width * scale, height: cell.height * scale)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var glyph: some View {
        switch kind {
        case .device:
            let width: CGFloat = (legend ? 15 : 17) * scale
            ZStack {
                Image(systemName: "rectangle.fill")
                    .resizable()
                    .frame(width: width, height: width * 12 / 17)
                    .foregroundColor(.secondary)
                Image(systemName: "waveform")
                    .resizable()
                    .scaledToFit()
                    .frame(width: width * 9 / 17, height: width * 7 / 17)
                    .foregroundColor(Color(uiColor: .secondarySystemGroupedBackground))
            }
        case .phone:
            symbol("iphone")
        case .server:
            symbol("server.rack")
        }
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .symbolRenderingMode(.monochrome)
            .font(.system(size: 15 * scale, weight: .regular))
            .environment(\.symbolVariants, .none)
            .foregroundColor(.secondary)
    }
}

struct HeroView: View {
    @ObservedObject var controller: SyncController
    @ObservedObject var model: TransferModel
    var openFirmware: () -> Void = {}

    var body: some View {
        Group {
            identity
            if let t = model.value {
                DownloadProgressView(transfer: t)
                stopButton
            } else if controller.running {
                runningView
                stopButton
            } else {
                idleRows
            }
        }
    }

    @ViewBuilder
    private var stopButton: some View {
        if controller.running {
            Button(HomeLogic.stopLabel(controller.stopState)) { controller.stopSync() }
                .disabled(!controller.canStop)
                .accessibilityLabel(controller.stopState == .stopping ? "Stopping" : "Stop sync")
        }
    }

    private var identity: some View {
        HStack(spacing: 12) {
            DeviceGlyph(width: 28, height: 21)
            VStack(alignment: .leading, spacing: 2) {
                Text(controller.selectedCard?.name ?? "")
                batteryLabel
                storageLabel
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// An ordinary action row, only for a real release and never while locked.
    @ViewBuilder
    private var updateRow: some View {
        if controller.selectedCard != nil, !controller.selectedReleased, !controller.accessLimited,
           let notice = FirmwarePolicy.notice(controller.firmwareStatus) {
            Button(action: openFirmware) {
                Text(notice.text)
                    .foregroundColor(notice.required ? .orange : .accentColor)
            }
            .accessibilityHint("Opens Device Update")
        }
    }

    @ViewBuilder
    private var batteryLabel: some View {
        if let battery = controller.selectedMeta?.battery {
            let meta = controller.selectedMeta
            let indicator = ChargeIndicator.make(charging: meta?.charging, usb: meta?.usb, at: meta?.batteryAt, now: Date())
            HStack(spacing: 6) {
                Label("\(battery)%", systemImage: indicator?.symbol ?? ChargeIndicator.plainSymbol)
                if let indicator = indicator { Text(indicator.text) }
            }
            .font(.subheadline)
            .foregroundColor(.secondary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Battery \(battery) percent\(indicator.map { ", " + $0.text.lowercased() } ?? "")")
        }
    }

    @ViewBuilder
    private var storageLabel: some View {
        if let snap = controller.selectedMeta?.storage {
            Label(Fmt.storageCompact(snap.info), systemImage: "externaldrive")
                .font(.subheadline)
                .foregroundColor(snap.info.isLow ? .orange : .secondary)
                .accessibilityLabel("Device storage: \(Fmt.storageFreeText(snap.info))")
        }
    }

    private var runningView: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text(runningText)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private var runningText: String {
        if controller.runMode == .uploadsOnly { return "Uploading to server" }
        return controller.status
    }

    private var headline: IdleHeadline {
        return HomeLogic.idleHeadline(states: controller.rows.map { $0.state },
                                      pending: controller.pendingUploadCount,
                                      lastSyncOK: controller.lastSyncOK,
                                      serverOK: controller.serverStatus.isOK,
                                      hasLastSync: controller.lastSync != nil,
                                      syncPaused: FirmwarePolicy.syncPaused(controller.firmwareStatus))
    }

    @State private var confirmRestart = false

    @ViewBuilder
    private var stuckRows: some View {
        Label(Copy.Restart.stuckTitle, systemImage: "exclamationmark.triangle")
            .foregroundColor(.orange)
            .accessibilityElement(children: .combine)
        switch controller.restartPhase {
        case .restarting:
            HStack(spacing: 8) {
                ProgressView()
                Text(Copy.Restart.restarting).foregroundColor(.secondary)
            }
            .accessibilityElement(children: .combine)
        case .failed(let message):
            Text(message).font(.subheadline).foregroundColor(.secondary)
            Button(Copy.Link.retry) { controller.dismissRestartFailure(); controller.retryDeviceCheck() }
        case .idle:
            if controller.stuckAdvice == .restartButton {
                Button(Copy.Restart.button) { confirmRestart = true }
                    .disabled(!controller.restartAllowedNow)
            } else {
                Text(Copy.Restart.holdButton).font(.subheadline).foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private var idleRows: some View {
        if controller.probing {
            HStack(spacing: 8) {
                ProgressView()
                Text(Copy.Link.checking).foregroundColor(.secondary)
            }
            .accessibilityElement(children: .combine)
        } else if controller.deviceStuck || controller.restartPhase != .idle {
            stuckRows
        } else if controller.showHeartbeatNotice {
            Label(Copy.Detection.heartbeatDeclined, systemImage: "exclamationmark.circle")
                .font(.subheadline)
                .foregroundColor(.secondary)
        } else if let problem = controller.linkProblem {
            Label(problem, systemImage: "exclamationmark.circle")
                .foregroundColor(.secondary)
            Button(Copy.Link.retry) { controller.retryDeviceCheck() }
        }
        VStack(alignment: .leading, spacing: 2) {
            Text(headline.text)
            if controller.stopState != .stopped, let date = controller.lastSync {
                TimelineView(.periodic(from: Date(), by: 60)) { context in
                    Text(lastSyncText(date, now: context.date))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }
        }
        if controller.stopState == .stopped {
            stoppedNote
        }
        updateRow
        Button("Sync Now") { controller.syncNow() }
            .disabled(controller.running || !controller.canSync)
            .confirmationDialog(Copy.Restart.confirmTitle, isPresented: $confirmRestart, titleVisibility: .visible) {
                Button(Copy.Restart.button, role: .destructive) { controller.confirmRestart() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(Copy.Restart.confirmMessage)
            }
    }

    private var stoppedNote: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(HomeLogic.stoppedDetail)
            if controller.autoPausedByStop {
                Text(HomeLogic.autoPausedDetail)
            }
        }
        .font(.subheadline)
        .foregroundColor(.secondary)
    }

    private func lastSyncText(_ date: Date, now: Date) -> String {
        let relative = Fmt.relative(date, now: now)
        return controller.lastSyncOK ? "Synced \(relative)" : "Sync failed \(relative)"
    }
}

struct DownloadProgressView: View {
    var transfer: TransferProgress

    private var percentText: String {
        return "\(Fmt.percent(transfer.fraction))%"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits {
                HStack(alignment: .firstTextBaseline) {
                    Text("Downloading from device")
                    Spacer(minLength: 8)
                    Text(percentText).monospacedDigit().foregroundColor(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Downloading from device")
                    Text(percentText).monospacedDigit().foregroundColor(.secondary)
                }
            }
            .accessibilityHidden(true)
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .accessibilityHidden(true)
            ProgressView(value: transfer.fraction)
                .accessibilityLabel("Downloading from device")
                .accessibilityValue("\(Fmt.percent(transfer.fraction)) percent")
                .accessibilityHint("Recording \(transfer.fileIndex) of \(transfer.fileCount), \(transfer.fileName)")
            Text("Recording \(transfer.fileIndex) of \(transfer.fileCount)")
                .font(.caption)
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
            speedLine
        }
    }

    private var title: String {
        if let date = RecordingName.date(from: transfer.fileName) { return Fmt.rowDate(date) }
        return transfer.fileName
    }

    @ViewBuilder
    private var speedLine: some View {
        let speed = Fmt.speed(transfer.bytesPerSecond)
        let eta = Fmt.eta(transfer.etaSeconds)
        if speed != nil || eta != nil {
            ViewThatFits {
                HStack {
                    speedText(speed)
                    Spacer(minLength: 8)
                    etaText(eta)
                }
                VStack(alignment: .leading, spacing: 2) {
                    speedText(speed)
                    etaText(eta)
                }
            }
            .font(.caption)
            .foregroundColor(.secondary)
            .monospacedDigit()
        } else {
            Text("Measuring speed…")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private func speedText(_ speed: String?) -> some View {
        if let speed = speed { Text(speed) }
    }

    @ViewBuilder
    private func etaText(_ eta: String?) -> some View {
        if let eta = eta { Text(eta) }
    }
}

struct RecordingRowView: View {
    var row: UnifiedRow
    @ObservedObject var player: InlinePlayer
    var config: ServerConfig?
    var deviceCheckedAt: Date?
    var freshness: ServerListFreshness
    var progress: TransferModel? = nil
    @Environment(\.dynamicTypeSize) private var typeSize

    private var phase: RowPlayback { return player.state.phase(for: row.id) }

    private var title: String {
        if let date = row.date { return Fmt.rowDate(date) }
        return row.name
    }

    private var metaText: String {
        return "\(Fmt.duration(row.durationS)) · \(Fmt.size(row.size))"
    }

    private var hasLocations: Bool { return row.onDevice || row.onPhone || row.onServer }

    private func play() {
        player.tap(row.id, name: row.name, config: config)
    }

    var body: some View {
        HStack(spacing: 13) {
            leadingIcon
            content
        }
        .overlay(alignment: .bottom) { progressLine }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(HomeLogic.recordingAccessibility(row: row,
                                                              playback: phase,
                                                              fraction: player.state.fraction(for: row.id),
                                                              deviceCheckedAt: deviceCheckedAt,
                                                              freshness: freshness,
                                                              now: Date()))
        .modifier(PlaybackActions(enabled: row.playable, name: HomeLogic.playActionName(phase), action: play))
    }

    @ViewBuilder
    private var content: some View {
        if typeSize.isAccessibilitySize {
            stacked
        } else {
            ViewThatFits(in: .horizontal) {
                inline
                stacked
            }
        }
    }

    private var inline: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    titleText
                    metaLine
                }
                Spacer(minLength: 8)
                LocationsGroup(row: row)
            }
            failureText
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 4) {
            titleText
            metaLine
            if hasLocations {
                LocationsGroup(row: row)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.top, 4)
            }
            failureText
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var titleText: some View {
        Text(title)
            .font(.body.weight(.medium))
            .foregroundColor(.primary)
    }

    private var metaLine: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                Text(metaText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                TransferSuffix(transfer: row.transfer, name: row.name, model: progress)
                    .padding(.leading, row.transfer.isActive ? 7 : 0)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(metaText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                TransferSuffix(transfer: row.transfer, name: row.name, model: progress)
            }
        }
    }

    @ViewBuilder
    private var failureText: some View {
        if let message = row.failure {
            Text(message)
                .font(.caption)
                .foregroundColor(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var leadingIcon: some View {
        if row.playable {
            Button(action: play) {
                playGlyph
                    .frame(minWidth: 28, minHeight: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityHidden(true)
        } else {
            Image(systemName: "waveform")
                .frame(width: 25)
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var playGlyph: some View {
        switch phase {
        case .idle, .paused:
            Image(systemName: "play.fill")
        case .playing:
            Image(systemName: "pause.fill")
        case .loading:
            ProgressView()
        case .failed:
            Image(systemName: "arrow.clockwise").foregroundColor(.red)
        }
    }

    @ViewBuilder
    private var progressLine: some View {
        let showing = phase == .playing || phase == .paused
        if showing {
            ProgressView(value: min(1, max(0, player.state.fraction(for: row.id))))
                .progressViewStyle(.linear)
                .accessibilityHidden(true)
        }
    }
}

private struct PlaybackActions: ViewModifier {
    var enabled: Bool
    var name: String
    var action: () -> Void

    func body(content: Content) -> some View {
        if enabled {
            content
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { action() }
                .accessibilityAction(named: name) { action() }
        } else {
            content
        }
    }
}

struct LocationsGroup: View {
    var row: UnifiedRow

    var body: some View {
        HStack(spacing: 7) {
            if row.onDevice { LocationGlyph(kind: .device) }
            if row.onPhone { LocationGlyph(kind: .phone) }
            if row.onServer { LocationGlyph(kind: .server) }
        }
        .fixedSize()
        .accessibilityHidden(true)
    }
}

struct TransferSuffix: View {
    var transfer: Transfer
    var name: String = ""
    var model: TransferModel? = nil

    var body: some View {
        switch transfer {
        case .downloading(let progress):
            HStack(spacing: 4) {
                arrow("arrow.down.circle")
                if let model = model {
                    LivePercent(model: model, name: name, fallback: progress)
                } else {
                    Text("\(Fmt.percent(progress))%")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                }
            }
            .accessibilityHidden(true)
        case .uploading:
            arrow("arrow.up.circle")
                .accessibilityHidden(true)
        case .none, .queuedDownload, .queuedUpload:
            EmptyView()
        }
    }

    private func arrow(_ name: String) -> some View {
        Image(systemName: name)
            .font(.callout)
            .foregroundColor(.accentColor)
    }
}

/// The percentage of the file being downloaded, read from the small transfer model so that only this text re-renders as
/// the bytes arrive (the recordings list itself is not rebuilt for progress).
struct LivePercent: View {
    @ObservedObject var model: TransferModel
    var name: String
    var fallback: Double

    var body: some View {
        let fraction = TransferProgressText.fraction(model.value, for: name, fallback: fallback)
        Text("\(Fmt.percent(fraction))%")
            .font(.caption.monospacedDigit())
            .foregroundColor(.secondary)
    }
}

extension Transfer {
    var isActive: Bool {
        switch self {
        case .downloading, .uploading: return true
        case .none, .queuedDownload, .queuedUpload: return false
        }
    }
}
