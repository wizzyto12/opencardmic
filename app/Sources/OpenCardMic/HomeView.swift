import SwiftUI

struct HomeView: View {
    @ObservedObject var controller: SyncController
    var openSetup: () -> Void
    var openFirmware: () -> Void = {}
    @State private var player = InlinePlayer()

    var body: some View {
        List {
            firmwareSection
            bannerSection
            primarySection
            recordingsSection
        }
        .listStyle(.insetGrouped)
        .onAppear { player.keepAliveRunning = { controller.silentAudio.isRunning } }
    }

    @ViewBuilder
    private var firmwareSection: some View {
        if controller.selectedCard != nil, !controller.selectedReleased, let notice = FirmwarePolicy.notice(controller.firmwareStatus) {
            Section {
                Button { openFirmware() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: notice.required ? "exclamationmark.triangle" : "arrow.down.circle")
                            .foregroundColor(notice.required ? .orange : .blue)
                            .accessibilityHidden(true)
                        Text(notice.text)
                            .font(.subheadline)
                            .foregroundColor(.primary)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(Color(uiColor: .tertiaryLabel))
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens Device Update")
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
            HeroView(controller: controller, model: controller.transferModel)
        } else {
            stateContent
        }
    }

    @ViewBuilder
    private var stateContent: some View {
        switch controller.homeState {
        case .idle, .syncing:
            HeroView(controller: controller, model: controller.transferModel)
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

    private var showsRecordings: Bool {
        if controller.rows.isEmpty { return false }
        switch controller.homeState {
        case .idle, .syncing, .cardMissing, .released:
            return true
        case .noCard, .adding, .bluetoothOff, .bluetoothDenied, .bluetoothUnsupported, .preparing:
            return false
        }
    }

    private var recordingsTitle: String {
        if case .cardMissing = controller.homeState { return "Last seen" }
        return "Recordings"
    }

    @ViewBuilder
    private var recordingsSection: some View {
        if showsRecordings {
            let states = controller.rows.map { $0.state }
            Section {
                ForEach(controller.rows) { row in
                    RecordingRowView(row: row, player: player, config: controller.serverConfig)
                }
            } header: {
                RecordingsHeader(title: recordingsTitle,
                                 caption: HomeLogic.recordingsCaption(states: states, running: controller.running))
            }
        }
    }
}

struct RecordingsHeader: View {
    var title: String
    var caption: String

    var body: some View {
        ViewThatFits {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.title2.bold())
                Spacer(minLength: 8)
                Text(caption).font(.caption).foregroundColor(.secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title2.bold())
                Text(caption).font(.caption).foregroundColor(.secondary)
            }
        }
        .foregroundColor(.primary)
        .textCase(nil)
        .padding(.top, 14)
        .padding(.bottom, 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

struct HeroView: View {
    @ObservedObject var controller: SyncController
    @ObservedObject var model: TransferModel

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
        HStack(spacing: 13) {
            DeviceGlyph()
            VStack(alignment: .leading, spacing: 3) {
                Text(controller.selectedCard?.name ?? "")
                    .font(.headline)
                batteryLabel
                storageLabel
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var batteryLabel: some View {
        if let battery = controller.selectedMeta?.battery {
            let charging = controller.selectedMeta?.charging == true
            Label("\(battery)%", systemImage: charging ? "battery.100.bolt" : "battery.100")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .accessibilityLabel("Battery at last connection: \(battery) percent")
        }
    }

    @ViewBuilder
    private var storageLabel: some View {
        if let snap = controller.selectedMeta?.storage {
            Label(Fmt.storageCompact(snap.info), systemImage: "externaldrive")
                .font(.subheadline)
                .foregroundColor(snap.info.isLow ? .orange : .secondary)
                .accessibilityLabel("Device storage at last connection: \(Fmt.storageFreeText(snap.info))")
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

    private var idleView: some View {
        VStack(alignment: .leading, spacing: 22) {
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
                Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.roundedRectangle(radius: 12))
            .controlSize(.large)
            .tint(.blue)
            .disabled(controller.running || controller.selectedCard == nil || controller.addPhase != nil
                      || controller.firmwareBusy || FirmwarePolicy.syncPaused(controller.firmwareStatus))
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
        return controller.lastSyncOK ? "Last synced \(relative)" : "Last attempt \(relative)"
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
            Text(transfer.fileName)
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
            speedLine
        }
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
    var row: RecordingRow
    @ObservedObject var player: InlinePlayer
    var config: ServerConfig?

    private var playable: Bool {
        return InlinePlaybackRules.isPlayable(state: row.state, name: row.name)
    }

    private var phase: RowPlayback { return player.state.phase(for: row.name) }

    private var title: String {
        if let date = row.date { return Fmt.rowDate(date) }
        return row.name
    }

    private var metaText: String {
        return "\(Fmt.duration(row.durationS)) · \(Fmt.size(row.size))"
    }

    private var failureMessage: String? {
        if case .failed(let message) = row.state { return message }
        return nil
    }

    var body: some View {
        HStack(spacing: 13) {
            leadingIcon
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.body.weight(.medium))
                Text(metaText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                if let message = failureMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            RecordingStateView(state: row.state)
                .frame(minWidth: 26)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 52)
        .overlay(alignment: .bottom) { progressLine }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(Fmt.spokenDuration(row.durationS)), \(Fmt.size(row.size)), \(HomeLogic.stateAccessibility(row.state))")
        .accessibilityActions {
            if playable {
                Button(playActionName) { player.tap(row.name, config: config) }
            }
        }
    }

    private var playActionName: String {
        switch phase {
        case .idle, .paused: return "Play recording"
        case .playing: return "Pause playback"
        case .loading: return "Cancel loading"
        case .failed: return "Retry playback"
        }
    }

    @ViewBuilder
    private var leadingIcon: some View {
        if playable {
            Button { player.tap(row.name, config: config) } label: {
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
                .foregroundColor(.primary)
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
                        .frame(width: geo.size.width * CGFloat(player.state.fraction(for: row.name)))
                }
            }
            .frame(height: 2)
            .accessibilityHidden(true)
        }
    }
}

struct RecordingStateView: View {
    var state: RecordingState

    var body: some View {
        switch state {
        case .onServer, .uploaded:
            Image(systemName: "checkmark.circle")
                .font(.title3)
                .foregroundColor(.secondary)
        case .waiting:
            Image(systemName: "arrow.down.circle")
                .font(.title3)
                .foregroundColor(.secondary)
        case .downloading(let progress):
            ProgressRing(value: progress)
        case .pendingUpload:
            Image(systemName: "arrow.up.circle")
                .font(.title3)
                .foregroundColor(.secondary)
        case .uploading:
            Image(systemName: "arrow.up.circle.fill")
                .font(.title3)
                .foregroundColor(.blue)
        case .failed:
            Image(systemName: "exclamationmark.circle")
                .font(.title3)
                .foregroundColor(.red)
        }
    }
}
