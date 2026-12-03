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
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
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
                        .buttonStyle(TileProminentStyle())
                }
            }
        case .noCard:
            RecoveryTile(icon: .device, title: "No device added", line: nil) {
                Button { controller.startAddCard() } label: {
                    Label("Add Device", systemImage: "plus")
                }
                .buttonStyle(TileProminentStyle())
            }
        case .adding(let phase):
            AddingTile(controller: controller, phase: phase)
        case .bluetoothOff:
            RecoveryTile(icon: .symbol("antenna.radiowaves.left.and.right.slash"),
                         title: "Bluetooth is off",
                         line: "Turn it on in Settings → Bluetooth.") {
                Button("Settings") { controller.openAppSettings() }
                    .buttonStyle(TileProminentStyle())
            }
        case .bluetoothDenied:
            if controller.bluetoothRestricted {
                RecoveryTile(icon: .symbol("lock"), title: "Bluetooth access is restricted", line: nil) {
                    EmptyView()
                }
            } else {
                RecoveryTile(icon: .symbol("lock"), title: "Bluetooth access is off", line: nil) {
                    Button("Allow in Settings") { controller.openAppSettings() }
                        .buttonStyle(TileProminentStyle())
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
                    .buttonStyle(TileProminentStyle())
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
                                 freshness: freshness)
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
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if note.retry {
                Button("Retry", action: retry)
                    .buttonStyle(.borderless)
                    .frame(minHeight: 44)
                    .accessibilityLabel("Retry loading server recordings")
            }
        }
        .frame(minHeight: 44)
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
            VStack(alignment: .leading, spacing: 4) {
                Text("No recordings yet")
                    .font(.headline)
                Text("Record on your device, then tap Sync Now.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }

    private func loading(_ text: String) -> some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text(text)
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }

    private func failure(_ text: String, action: @escaping () -> Void, label: String) -> some View {
        HStack(spacing: 8) {
            Text(text)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Retry", action: action)
                .buttonStyle(.borderless)
                .frame(minHeight: 44)
                .accessibilityLabel(label)
        }
        .frame(minHeight: 44)
    }
}

struct RecordingsHeader: View {
    var rows: [UnifiedRow]
    var deviceCheckedAt: Date?
    var refresh: (() -> Void)?

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 60)) { context in
            VStack(alignment: .leading, spacing: 0) {
                titleBlock(now: context.date)
                if !rows.isEmpty {
                    LocationLegend()
                        .padding(.top, 8)
                        .padding(.bottom, 10)
                }
            }
            .foregroundColor(.primary)
            .textCase(nil)
            .padding(.top, 14)
            .padding(.bottom, rows.isEmpty ? 4 : 0)
        }
    }

    @ViewBuilder
    private func titleBlock(now: Date) -> some View {
        let block = VStack(alignment: .leading, spacing: 4) {
            Text(HomeLogic.recordingsTitle).font(.title2.bold())
            if let caption = HomeLogic.deviceCheckedCaption(rows: rows, checkedAt: deviceCheckedAt, now: now) {
                Text(caption).font(.caption).foregroundColor(.secondary)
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
        VStack(alignment: .leading, spacing: 22) {
            identity
            if let t = model.value {
                VStack(alignment: .leading, spacing: 16) {
                    DownloadProgressView(transfer: t)
                    stopButton
                }
            } else if controller.running {
                VStack(alignment: .leading, spacing: 16) {
                    runningView
                    stopButton
                }
            } else {
                idleView
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .heroSurface()
    }

    @ViewBuilder
    private var stopButton: some View {
        if controller.running {
            Button { controller.stopSync() } label: {
                Text(HomeLogic.stopLabel(controller.stopState))
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.roundedRectangle(radius: 12))
            .controlSize(.large)
            .tint(.blue)
            .disabled(!controller.canStop)
            .accessibilityLabel(controller.stopState == .stopping ? "Stopping" : "Stop sync")
        }
    }

    private var identity: some View {
        HStack(alignment: .top, spacing: 8) {
            HStack(spacing: 13) {
                DeviceGlyph()
                VStack(alignment: .leading, spacing: 3) {
                    Text(controller.selectedCard?.name ?? "")
                        .font(.headline)
                    batteryLabel
                    storageLabel
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            updateLink
        }
    }

    /// Small link in the device card's top-right corner, only for a real release and never while locked.
    @ViewBuilder
    private var updateLink: some View {
        if controller.selectedCard != nil, !controller.selectedReleased, !controller.accessLimited,
           let notice = FirmwarePolicy.notice(controller.firmwareStatus) {
            Button(action: openFirmware) {
                Text(notice.text)
                    .font(.footnote.weight(.medium))
                    .foregroundColor(notice.required ? .orange : .blue)
                    .multilineTextAlignment(.trailing)
                    .frame(minHeight: 44, alignment: .top)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, -10)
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
                .font(.title3.weight(.semibold))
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

    private var stuckView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").foregroundColor(.orange).accessibilityHidden(true)
                Text(Copy.Restart.stuckTitle).font(.subheadline.weight(.semibold))
            }
            switch controller.restartPhase {
            case .restarting:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(Copy.Restart.restarting).font(.subheadline).foregroundColor(.secondary)
                }
            case .failed(let message):
                Text(message).font(.subheadline).foregroundColor(.secondary)
                Button(Copy.Link.retry) { controller.dismissRestartFailure(); controller.retryDeviceCheck() }
                    .font(.subheadline).frame(minHeight: 44)
            case .idle:
                if controller.stuckAdvice == .restartButton {
                    Button(Copy.Restart.button) { confirmRestart = true }
                        .font(.subheadline).frame(minHeight: 44)
                        .disabled(!controller.restartAllowedNow)
                } else {
                    Text(Copy.Restart.holdButton).font(.subheadline).foregroundColor(.secondary)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .confirmationDialog(Copy.Restart.confirmTitle, isPresented: $confirmRestart, titleVisibility: .visible) {
            Button(Copy.Restart.button, role: .destructive) { controller.confirmRestart() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(Copy.Restart.confirmMessage)
        }
    }

    private var idleView: some View {
        VStack(alignment: .leading, spacing: 22) {
            if controller.probing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(Copy.Link.checking).font(.subheadline).foregroundColor(.secondary)
                }
                .accessibilityElement(children: .combine)
            } else if controller.deviceStuck || controller.restartPhase != .idle {
                stuckView
            } else if controller.showHeartbeatNotice {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle").foregroundColor(.orange).accessibilityHidden(true)
                    Text(Copy.Detection.heartbeatDeclined).font(.subheadline).foregroundColor(.secondary)
                }
                .accessibilityElement(children: .combine)
            } else if let problem = controller.linkProblem {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle").foregroundColor(.secondary).accessibilityHidden(true)
                    Text(problem).font(.subheadline).foregroundColor(.secondary)
                    Spacer(minLength: 8)
                    Button(Copy.Link.retry) { controller.retryDeviceCheck() }
                        .font(.subheadline)
                        .frame(minHeight: 44)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(headline.text)
                    .font(.title3.weight(.semibold))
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
            Button { controller.syncNow() } label: {
                Text("Sync Now")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.roundedRectangle(radius: 12))
            .controlSize(.large)
            .tint(.blue)
            .disabled(controller.running || !controller.canSync)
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
        .frame(maxWidth: .infinity, alignment: .leading)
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
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Downloading from device")
                    .font(.title3.weight(.semibold))
                Spacer(minLength: 8)
                Text(percentText)
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
                    .foregroundColor(.blue)
            }
            .accessibilityHidden(true)
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .accessibilityHidden(true)
            ProgressView(value: transfer.fraction)
                .tint(.blue)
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
        .frame(minHeight: 52)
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
                TransferSuffix(transfer: row.transfer)
                    .padding(.leading, row.transfer.isActive ? 7 : 0)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(metaText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                TransferSuffix(transfer: row.transfer)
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
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, -9.5)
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
            Image(systemName: "play.fill").foregroundColor(.blue)
        case .playing:
            Image(systemName: "pause.fill").foregroundColor(.blue)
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
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.secondary.opacity(0.25))
                    Rectangle().fill(Color.blue)
                        .frame(width: geo.size.width * CGFloat(player.state.fraction(for: row.id)))
                }
            }
            .frame(height: 2)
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

    var body: some View {
        switch transfer {
        case .downloading(let progress):
            HStack(spacing: 4) {
                arrow("arrow.down.circle")
                Text("\(Fmt.percent(progress))%")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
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
            .font(.system(size: 15, weight: .regular))
            .foregroundColor(.blue)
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
