import SwiftUI

/// Home: one native ScrollView owns scrolling. The device card, the server status and the recordings are content-sized
/// blocks inside it; locked, offline, released and no-device are states of the same page, not other screens.
struct HomeView: View {
    @ObservedObject var controller: SyncController
    var openSetup: () -> Void
    var openFirmware: () -> Void = {}
    @State private var player = InlinePlayer()

    var body: some View {
        ScrollView {
            if controller.accessLimited {
                LimitedHomeView(controller: controller)
                    .padding(HomeSurface.pagePadding)
            } else {
                VStack(alignment: .leading, spacing: HomeSurface.spacing) {
                    primaryContent
                    bannerSection
                    recordingsSection
                }
                .padding(HomeSurface.pagePadding)
            }
        }
        .background(HomeSurface.page.ignoresSafeArea())
        .modifier(RecordingsRefresh(enabled: controller.serverConfig != nil && !controller.accessLimited) {
            controller.checkFirmware(.explicit)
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
                         line: HomeLogic.releasedLine) {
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
            RecoveryTile(controller: controller, icon: .symbol("exclamationmark.circle"),
                         title: "\(name) isn't nearby",
                         line: "Another device may be connected to it.") {
                Button("Search Again") { controller.syncNow() }
                    .cardAction(prominent: true)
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
        return VStack(alignment: .leading, spacing: 10) {
            RecordingsHeader(rows: rows,
                             deviceCheckedAt: checkedAt,
                             refresh: configured ? { controller.refreshServerList() } : nil)
                .padding(.horizontal, 4)
            if note != nil || !rows.isEmpty || footer != .none {
                RecordingsCard {
                    if let note = note {
                        ServerNoteRow(note: note) { controller.refreshServerList() }
                            .padding(.horizontal, RecordingRowMetrics.horizontalPadding)
                            .padding(.vertical, RecordingRowMetrics.verticalPadding)
                        if !rows.isEmpty || footer != .none { RecordingSeparator(inset: RecordingRowMetrics.horizontalPadding) }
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
                        if !rows.isEmpty { RecordingSeparator(inset: RecordingRowMetrics.horizontalPadding) }
                        ListFooterRow(footer: footer,
                                      retryFirst: { controller.refreshServerList() },
                                      retryMore: { controller.loadMoreServerRecordings(retry: true) })
                            .padding(.horizontal, RecordingRowMetrics.horizontalPadding)
                            .padding(.vertical, 14)
                    }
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
        Divider().padding(.leading, CGFloat(inset))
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
            DeviceIdentityView(controller: controller)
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
            Button(Copy.Home.syncNow) { controller.syncNow() }
                .cardAction(prominent: true)
                .disabled(controller.running || !controller.canSync)
        }
    }

    /// One clearly tappable notice attached to the card, below the action. An optional update never displaces an
    /// active transfer; a required one says why sync is unavailable. Only for a real device, never while locked.
    @ViewBuilder
    private var updateNotice: some View {
        if controller.selectedCard != nil, !controller.selectedReleased, !controller.accessLimited,
           let notice = FirmwarePolicy.notice(controller.firmwareStatus),
           HomeUpdateNotice.visible(required: notice.required, transferActive: controller.running) {
            Button(action: openFirmware) {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: notice.required ? "exclamationmark.circle" : "arrow.down.circle")
                        .foregroundColor(notice.required ? .orange : .accentColor)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(notice.text)
                            .foregroundColor(notice.required ? .orange : .accentColor)
                        if notice.required {
                            Text(Copy.Home.updateRequiredWhy)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.secondary)
                        .accessibilityHidden(true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .tertiarySystemFill))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Copy.Home.updateOpens)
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
                .font(.subheadline)
                .foregroundColor(.secondary)
        case .linkProblem(let problem):
            CardStatusLine(icon: .symbol("exclamationmark.circle", .secondary), text: problem)
                .foregroundColor(.secondary)
            Button(Copy.Link.retry) { controller.retryDeviceCheck() }
                .buttonStyle(.bordered)
        case .headline:
            EmptyView()
        }
        headlineBlock
    }

    private var headlineBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(headline.text)
                .fixedSize(horizontal: false, vertical: true)
            if controller.stopState != .stopped, let date = controller.lastSync {
                TimelineView(.periodic(from: Date(), by: 60)) { context in
                    Text(lastSyncText(date, now: context.date))
                        .font(.subheadline)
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
            Text(message).font(.subheadline).foregroundColor(.secondary)
            Button(Copy.Link.retry) { controller.dismissRestartFailure(); controller.retryDeviceCheck() }
                .buttonStyle(.bordered)
        case .idle:
            if controller.stuckAdvice == .restartButton {
                Button(Copy.Restart.button) { confirmRestart = true }
                    .buttonStyle(.bordered)
                    .disabled(!controller.restartAllowedNow)
            } else {
                Text(Copy.Restart.holdButton).font(.subheadline).foregroundColor(.secondary)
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
        .font(.subheadline)
        .foregroundColor(.secondary)
    }

    private func lastSyncText(_ date: Date, now: Date) -> String {
        let relative = Fmt.relative(date, now: now)
        return controller.lastSyncOK ? "Synced \(relative)" : "Sync failed \(relative)"
    }
}

/// The transfer inside the device card. Plain stacks that wrap with the text, no `ViewThatFits`, no fixed heights: the
/// card grows with its content at any text size.
struct DownloadProgressView: View {
    var transfer: TransferProgress

    private var percentText: String {
        return "\(Fmt.percent(transfer.fraction))%"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(Copy.Home.downloading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Text(percentText)
                    .monospacedDigit()
                    .foregroundColor(.secondary)
                    .fixedSize()
            }
            .accessibilityHidden(true)
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            ProgressView(value: transfer.fraction)
                .accessibilityLabel(Copy.Home.downloading)
                .accessibilityValue("\(Fmt.percent(transfer.fraction)) percent")
                .accessibilityHint("Recording \(transfer.fileIndex) of \(transfer.fileCount), \(transfer.fileName)")
            Text(detailLine)
                .font(.caption)
                .foregroundColor(.secondary)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
        }
    }

    private var title: String {
        if let date = RecordingName.date(from: transfer.fileName) { return Fmt.rowDate(date) }
        return transfer.fileName
    }

    /// One wrapping line: file count, then speed and time left when known.
    private var detailLine: String {
        var parts = ["Recording \(transfer.fileIndex) of \(transfer.fileCount)"]
        let speed = Fmt.speed(transfer.bytesPerSecond)
        let eta = Fmt.eta(transfer.etaSeconds)
        if speed == nil && eta == nil {
            parts.append(Copy.Home.measuring)
        } else {
            if let speed = speed { parts.append(speed) }
            if let eta = eta { parts.append(eta) }
        }
        return parts.joined(separator: " · ")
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
        HStack(alignment: .top, spacing: CGFloat(RecordingRowMetrics.laneGap)) {
            leadingIcon
            VStack(alignment: .leading, spacing: 6) {
                content
                    .frame(minHeight: CGFloat(RecordingRowMetrics.leadingLane) - 6, alignment: .center)
                if playbackActive { progressLine }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, CGFloat(RecordingRowMetrics.horizontalPadding))
        .padding(.vertical, CGFloat(RecordingRowMetrics.verticalPadding) - 3)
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

    /// The leading lane: a full 44 pt hit area for the real Button, or the plain glyph of the same width.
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
            Image(systemName: "waveform")
                .frame(width: lane, height: lane)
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

    /// In the row's layout (it reserves its own space), not an overlay on the separator.
    private var progressLine: some View {
        ProgressView(value: min(1, max(0, player.state.fraction(for: row.id))))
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