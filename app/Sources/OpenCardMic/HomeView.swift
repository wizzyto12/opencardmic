import SwiftUI

/// Home: one native ScrollView owns scrolling. The device card, the server status and the recordings are content-sized
/// blocks inside it; locked, offline, released and no-device are states of the same page, not other screens.
struct HomeView: View {
    @ObservedObject var controller: SyncController
    var openSetup: () -> Void
    var openFirmware: () -> Void = {}
    var openSettings: () -> Void = {}
    @State private var player = InlinePlayer()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: HomeSurface.spacing) {
                HomeTitleRow(showsSettings: !controller.accessLimited,
                             settingsDisabled: controller.addPhase != nil,
                             openSettings: openSettings)
                if controller.accessLimited {
                    LimitedHomeView(controller: controller)
                } else {
                    bannerSection
                    primaryContent
                    recordingsSection
                }
            }
            .padding(.horizontal, HomeSurface.pagePadding)
            .padding(.top, 8)
            .padding(.bottom, HomeSurface.pagePadding)
        }
        .background(HomeSurface.page.ignoresSafeArea())
        .tint(BoardColor.link)
        .modifier(RecordingsRefresh(enabled: !controller.accessLimited) {
            controller.checkFirmware(.explicit)
            controller.refreshCardOnPull()
            await controller.refreshServerListAndWait()
        })
        .onAppear { player.keepAliveRunning = { controller.silentAudio.isRunning } }
    }

    @ViewBuilder
    private var bannerSection: some View {
        if let kind = HomeLogic.banner(status: controller.serverStatus,
                                       pending: controller.pendingUploadCount,
                                       running: controller.running) {
            ServerBanner(kind: kind, controller: controller, openSetup: openSetup)
                .padding(.bottom, -4)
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
            RecoveryTile(controller: controller, icon: .device,
                         title: "\(name) is released",
                         line: HomeLogic.releasedLine,
                         showsMetrics: true) {
                if let serial = controller.selectedSerial {
                    Button("Reconnect") { controller.reconnectCard(serial) }.cardAction(prominent: true)
                }
            }
        case .noCard:
            RecoveryTile(controller: controller, icon: .device, title: "No device added", line: nil,
                         showsIdentity: false) {
                Button { controller.startAddCard() } label: {
                    Label("Add Device", systemImage: "plus")
                }
                .cardAction(prominent: true)
            }
        case .adding(let phase):
            AddingTile(controller: controller, phase: phase)
        case .bluetoothOff:
            RecoveryTile(controller: controller, icon: .symbol("antenna.radiowaves.left.and.right.slash"),
                         title: "Bluetooth is off",
                         line: "Turn it on in Settings → Bluetooth.") {
                Button("Settings") { controller.openAppSettings() }.cardAction(prominent: true)
            }
        case .bluetoothDenied:
            if controller.bluetoothRestricted {
                RecoveryTile(controller: controller, icon: .symbol("lock"), title: "Bluetooth access is restricted", line: nil) {
                    EmptyView()
                }
            } else {
                RecoveryTile(controller: controller, icon: .symbol("lock"), title: "Bluetooth access is off", line: nil) {
                    Button("Allow in Settings") { controller.openAppSettings() }.cardAction(prominent: true)
                }
            }
        case .bluetoothUnsupported:
            RecoveryTile(controller: controller, icon: .symbol("antenna.radiowaves.left.and.right.slash"),
                         title: "Bluetooth isn't supported",
                         line: nil) {
                EmptyView()
            }
        case .preparing:
            RecoveryTile(controller: controller, icon: .spinner, title: "Preparing Bluetooth…", line: nil) {
                EmptyView()
            }
        case .cardMissing(let name):
            RecoveryTile(controller: controller, icon: .symbol("antenna.radiowaves.left.and.right.slash"),
                         title: "\(name) isn't nearby",
                         line: "Another device may be connected to it.",
                         showsMetrics: true) {
                Button("Search Again") { controller.syncNow(userInitiated: true) }
                    .cardAction()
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
        return VStack(alignment: .leading, spacing: 12) {
            RecordingsHeader(rows: rows,
                             deviceCheckedAt: checkedAt,
                             refresh: configured ? { controller.refreshServerList() } : nil)
                .padding(.horizontal, 4)
                .padding(.top, 9)
            if note != nil || !rows.isEmpty || footer != .none {
                RecordingsCard {
                    if let note = note {
                        ServerNoteRow(note: note) { controller.refreshServerList() }
                            .padding(.horizontal, RecordingRowMetrics.trailingPadding + 2)
                            .padding(.vertical, RecordingRowMetrics.verticalPadding)
                        if !rows.isEmpty || footer != .none { RecordingSeparator(inset: RecordingRowMetrics.trailingPadding + 2) }
                    }
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 { RecordingSeparator() }
                        RecordingRowView(row: row,
                                         player: player,
                                         config: controller.serverConfig,
                                         deviceCheckedAt: checkedAt,
                                         freshness: freshness,
                                         progress: controller.transferModel)
                            .onAppear {
                                guard HomeLogic.shouldLoadMore(index: index, count: rows.count, status) else { return }
                                controller.loadMoreServerRecordings()
                            }
                    }
                    if footer != .none {
                        if !rows.isEmpty { RecordingSeparator(inset: RecordingRowMetrics.trailingPadding + 2) }
                        ListFooterRow(footer: footer,
                                      retryFirst: { controller.refreshServerList() },
                                      retryMore: { controller.loadMoreServerRecordings(retry: true) })
                            .padding(.horizontal, RecordingRowMetrics.trailingPadding + 2)
                            .padding(.vertical, 14)
                    }
                }
                if !rows.isEmpty {
                    LocationLegend()
                        .padding(.horizontal, 6)
                }
            }
        }
    }
}

/// The recordings container: rounded, content-sized, rows separated by one consistent hairline. Lazy, so the rows'
/// `onAppear` (load more) fires only as they scroll near.
struct RecordingsCard<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(HomeSurface.card)
            .clipShape(RoundedRectangle(cornerRadius: HomeSurface.radius, style: .continuous))
    }
}

/// The same hairline for every row, starting under the row text.
struct RecordingSeparator: View {
    var inset: Double = RecordingRowMetrics.separatorInset

    var body: some View {
        Hairline()
            .padding(.leading, CGFloat(inset))
            .padding(.trailing, CGFloat(RecordingRowMetrics.trailingPadding))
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
                    .frame(minHeight: 44)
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
            ProgressView().controlSize(.small).tint(.secondary)
            Text(text)
                .font(.footnote)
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
            titleBlock(now: context.date)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func titleBlock(now: Date) -> some View {
        let block = VStack(alignment: .leading, spacing: 2) {
            Text(HomeLogic.recordingsTitle)
                .font(.title3.weight(.semibold))
            if let caption = HomeLogic.deviceCheckedCaption(rows: rows, checkedAt: deviceCheckedAt, now: now) {
                Text(caption)
                    .font(.caption)
                    .foregroundColor(.secondary)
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
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(HomeLogic.legendAccessibility)
    }

    private var horizontal: some View {
        HStack(spacing: 15) {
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
        HStack(spacing: 4) {
            LocationGlyph(kind: kind)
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

/// Small outlined location glyphs (the board's), ~12 pt and secondary, scaling gently with text.
struct LocationGlyph: View {
    let kind: LocationKind
    @ScaledMetric(relativeTo: .caption) private var scale: CGFloat = 1

    var body: some View {
        glyph
            .frame(width: 15 * scale, height: 14 * scale)
            .foregroundColor(.secondary)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var glyph: some View {
        switch kind {
        case .device:
            ZStack {
                RoundedRectangle(cornerRadius: 3 * scale, style: .continuous)
                    .stroke(lineWidth: 1)
                    .frame(width: 14 * scale, height: 10 * scale)
                Image(systemName: "waveform")
                    .font(.system(size: 6 * scale, weight: .regular))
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
            .font(.system(size: 12 * scale, weight: .regular))
            .environment(\.symbolVariants, .none)
    }
}

/// The device card: identity, one status slot, the transfer integrated when there is one, the action, and the update
/// notice. Everything is content-sized inside Home's single ScrollView. The transfer reads the small `TransferModel`
/// here, so only this card (never the recording rows) re-renders as bytes arrive.
struct HeroView: View {
    @ObservedObject var controller: SyncController
    @ObservedObject var model: TransferModel
    var openFirmware: () -> Void = {}
    @State private var confirmRestart = false

    var body: some View {
        HomeCard {
            DeviceIdentityView(info: DeviceIdentityInfo(controller: controller))
                .padding(.bottom, 5)
            if let t = model.value {
                DownloadProgressView(transfer: t)
            } else if controller.running {
                runningView
            } else {
                idleStatus
            }
            action
            updateNotice
        }
        .confirmationDialog(Copy.Restart.confirmTitle, isPresented: $confirmRestart, titleVisibility: .visible) {
            Button(Copy.Restart.button, role: .destructive) { controller.confirmRestart() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(Copy.Restart.confirmMessage)
        }
    }

    @ViewBuilder
    private var action: some View {
        if controller.running {
            Button(HomeLogic.stopLabel(controller.stopState)) { controller.stopSync() }
                .cardAction()
                .disabled(!controller.canStop)
                .accessibilityLabel(controller.stopState == .stopping ? "Stopping" : "Stop sync")
        } else {
            Button(Copy.Home.syncNow) { controller.syncNow(userInitiated: true) }
                .cardAction()
                .disabled(controller.running || !controller.canSync)
        }
    }

    /// Attached to the card below the action. An optional update never displaces an active transfer; a required one says
    /// why sync is unavailable. Only for a real device, never while locked.
    @ViewBuilder
    private var updateNotice: some View {
        if controller.selectedCard != nil, !controller.selectedReleased, !controller.accessLimited,
           let notice = FirmwarePolicy.notice(controller.firmwareStatus),
           HomeUpdateNotice.visible(required: notice.required, transferActive: controller.running) {
            UpdateNoticeRow(notice: notice, open: openFirmware)
        }
    }

    private var runningView: some View {
        CardStatusLine(icon: .spinner, text: runningText)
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

    private var statusKind: DeviceStatusKind {
        return DeviceStatusKind.resolve(probing: controller.probing,
                                        stuck: controller.deviceStuck,
                                        restartActive: controller.restartPhase != .idle,
                                        heartbeatNotice: controller.showHeartbeatNotice,
                                        linkProblem: controller.linkProblem)
    }

    @ViewBuilder
    private var idleStatus: some View {
        switch statusKind {
        case .checking:
            CardStatusLine(icon: .spinner, text: Copy.Link.checking)
                .foregroundColor(.secondary)
        case .stuck:
            stuckRows
        case .heartbeatDeclined:
            CardStatusLine(icon: .symbol("exclamationmark.circle", .secondary), text: Copy.Detection.heartbeatDeclined)
                .foregroundColor(.secondary)
        case .linkProblem(let problem):
            CardStatusLine(icon: .symbol("exclamationmark.circle", .secondary), text: problem)
                .foregroundColor(.secondary)
            Button(Copy.Link.retry) { controller.retryDeviceCheck() }
                .cardAction()
        case .headline:
            EmptyView()
        }
        headlineBlock
    }

    private var headlineBlock: some View {
        VStack(alignment: .leading, spacing: 3) {
            if headline == .upToDate {
                CardStatusLine(icon: .symbol("checkmark.circle", BoardColor.success), text: headline.text)
            } else {
                Text(headline.text)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if controller.stopState != .stopped, let date = controller.lastSync {
                TimelineView(.periodic(from: Date(), by: 60)) { context in
                    Text(lastSyncText(date, now: context.date))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            if controller.stopState == .stopped {
                stoppedNote
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var stuckRows: some View {
        CardStatusLine(icon: .symbol("exclamationmark.triangle", .orange), text: Copy.Restart.stuckTitle)
            .foregroundColor(.orange)
        switch controller.restartPhase {
        case .restarting:
            CardStatusLine(icon: .spinner, text: Copy.Restart.restarting)
                .foregroundColor(.secondary)
        case .failed(let message):
            Text(message).font(.footnote).foregroundColor(.secondary)
            Button(Copy.Link.retry) { controller.dismissRestartFailure(); controller.retryDeviceCheck() }
                .cardAction()
        case .idle:
            if controller.stuckAdvice == .restartButton {
                Button(Copy.Restart.button) { confirmRestart = true }
                    .cardAction()
                    .disabled(!controller.restartAllowedNow)
            } else {
                Text(Copy.Restart.holdButton).font(.footnote).foregroundColor(.secondary)
            }
        }
    }

    private var stoppedNote: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(HomeLogic.stoppedDetail)
            if controller.autoPausedByStop {
                Text(HomeLogic.autoPausedDetail)
            }
        }
        .font(.footnote)
        .foregroundColor(.secondary)
    }

    private func lastSyncText(_ date: Date, now: Date) -> String {
        let relative = Fmt.relative(date, now: now)
        return controller.lastSyncOK ? "Synced \(relative)" : "Sync failed \(relative)"
    }
}

/// The transfer inside the device card, laid out as the board: "↓ Downloading from device", then the file and its
/// percentage on one row, the bar, and the file count with speed and time left split left/right (stacked when they do
/// not fit). Plain stacks, no fixed heights: the card grows with its content at any text size.
struct DownloadProgressView: View {
    var transfer: TransferProgress
    @Environment(\.dynamicTypeSize) private var typeSize

    private var percentText: String {
        return "\(Fmt.percent(transfer.fraction))%"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            CardStatusLine(icon: .symbol("arrow.down", .primary), text: Copy.Home.downloading)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Text(percentText)
                        .monospacedDigit()
                        .fixedSize()
                }
                .font(.subheadline)
                .accessibilityHidden(true)
                BoardProgressBar(value: transfer.fraction)
                    .accessibilityElement()
                    .accessibilityLabel(Copy.Home.downloading)
                    .accessibilityValue("\(Fmt.percent(transfer.fraction)) percent")
                    .accessibilityHint("Recording \(transfer.fileIndex) of \(transfer.fileCount), \(transfer.fileName)")
                detail
                    .accessibilityHidden(true)
            }
        }
    }

    private var title: String {
        if let date = RecordingName.date(from: transfer.fileName) { return Fmt.rowDate(date) }
        return transfer.fileName
    }

    private var countText: String { return "Recording \(transfer.fileIndex) of \(transfer.fileCount)" }

    /// Speed and time left, or the measuring note.
    private var rateText: String {
        let speed = Fmt.speed(transfer.bytesPerSecond)
        let eta = Fmt.eta(transfer.etaSeconds)
        if speed == nil && eta == nil { return Copy.Home.measuring }
        return [speed, eta].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder
    private var detail: some View {
        if typeSize.isAccessibilitySize {
            stackedDetail
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(countText)
                    Spacer(minLength: 8)
                    Text(rateText)
                }
                .font(.caption)
                .foregroundColor(.secondary)
                .monospacedDigit()
                stackedDetail
            }
        }
    }

    private var stackedDetail: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(countText)
            Text(rateText)
        }
        .font(.caption)
        .foregroundColor(.secondary)
        .monospacedDigit()
        .fixedSize(horizontal: false, vertical: true)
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

    private var playbackActive: Bool { return phase == .playing || phase == .paused }

    var body: some View {
        HStack(alignment: .center, spacing: CGFloat(RecordingRowMetrics.laneGap)) {
            leadingIcon
            VStack(alignment: .leading, spacing: 6) {
                content
                if playbackActive { progressLine }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, CGFloat(RecordingRowMetrics.leadingPadding))
        .padding(.trailing, CGFloat(RecordingRowMetrics.trailingPadding))
        .padding(.vertical, CGFloat(RecordingRowMetrics.verticalPadding))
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
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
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
        VStack(alignment: .leading, spacing: 3) {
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
            .font(.subheadline.weight(.medium))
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
            VStack(alignment: .leading, spacing: 3) {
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

    /// The leading lane: the play control with a full 44 pt hit area. A recording that cannot be played keeps the empty
    /// lane (no glyph), so the text and the separators still line up.
    @ViewBuilder
    private var leadingIcon: some View {
        let lane = CGFloat(RecordingRowMetrics.leadingLane)
        if row.playable {
            Button(action: play) {
                playGlyph
                    .frame(width: lane, height: lane)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityHidden(true)
        } else {
            Color.clear
                .frame(width: lane, height: lane)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var playGlyph: some View {
        switch phase {
        case .idle, .paused:
            Image(systemName: "play.fill").font(.system(size: 16))
        case .playing:
            Image(systemName: "pause.fill").font(.system(size: 16))
        case .loading:
            ProgressView()
        case .failed:
            Image(systemName: "arrow.clockwise").font(.system(size: 16)).foregroundColor(.red)
        }
    }

    /// In the row's layout (it reserves its own space), not an overlay on the separator.
    private var progressLine: some View {
        PlaybackProgressLine(progress: player.progress)
    }
}

/// The only view that observes the 250 ms progress; it exists just for the row that is playing or paused.
private struct PlaybackProgressLine: View {
    @ObservedObject var progress: PlaybackProgressModel

    var body: some View {
        ProgressView(value: min(1, max(0, progress.fraction)))
            .progressViewStyle(.linear)
            .accessibilityHidden(true)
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
        HStack(spacing: 6) {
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
                arrow("arrow.down")
                if let model = model {
                    LivePercent(model: model, name: name, fallback: progress)
                } else {
                    Text("\(Fmt.percent(progress))%")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(BoardColor.link)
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
            .font(.caption2.weight(.semibold))
            .foregroundColor(BoardColor.link)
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
            .foregroundColor(BoardColor.link)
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