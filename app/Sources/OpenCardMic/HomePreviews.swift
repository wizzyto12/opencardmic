#if DEBUG
import SwiftUI

/// Fixture-driven previews of Home's states for the approved board (dark, 390 pt wide), so a CI screenshot job can render
/// them without a device or a controller. They compose the same building blocks as `HomeView`.
private enum HomeFixtures {
    static let identity = DeviceIdentityInfo(
        name: "AI Note-B20E",
        color: .black,
        battery: 70,
        indicator: nil,
        storage: StorageInfo(usedKB: 608_174, totalKB: 60_817_408))

    static var charging: DeviceIdentityInfo {
        var i = identity
        i.indicator = ChargeIndicator(charging: true, usb: false)
        return i
    }

    static let transfer = TransferProgress(fileName: "20261203_180300.opus",
                                           receivedBytes: 65_000,
                                           totalBytes: 936_000,
                                           bytesPerSecond: 39_000,
                                           etaSeconds: 23,
                                           fileIndex: 3,
                                           fileCount: 3)

    static func row(_ name: String, transfer: Transfer = .none, playable: Bool = true) -> UnifiedRow {
        return UnifiedRow(id: name, name: name, date: RecordingName.date(from: name), durationS: 234, size: 936_000,
                          onDevice: true, onPhone: true, onServer: true, serverID: nil, transfer: transfer,
                          failure: nil, playable: playable, fromSelectedDevice: true)
    }

    static let rows = [row("20261203_180300.opus", transfer: .downloading(0.07)),
                       row("20261203_174800.opus"),
                       row("20261203_171200.opus")]
}

private struct PreviewRecordings: View {
    @StateObject private var player = InlinePlayer()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            RecordingsHeader(rows: HomeFixtures.rows, deviceCheckedAt: Date(), refresh: nil)
                .padding(.horizontal, 4)
                .padding(.top, 9)
            RecordingsCard {
                ForEach(Array(HomeFixtures.rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 { RecordingSeparator() }
                    RecordingRowView(row: row, player: player, config: nil, deviceCheckedAt: Date(), freshness: .current)
                }
            }
            LocationLegend().padding(.horizontal, 6)
        }
    }
}

private struct PreviewScreen<Card: View>: View {
    var showsSettings = true
    @ViewBuilder var card: () -> Card

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: HomeSurface.spacing) {
                HomeTitleRow(showsSettings: showsSettings, settingsDisabled: false, openSettings: {})
                card()
                if showsSettings { PreviewRecordings() }
            }
            .padding(.horizontal, HomeSurface.pagePadding)
            .padding(.top, 8)
        }
        .background(HomeSurface.page.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}

struct HomeStatesPreviews: PreviewProvider {
    static var previews: some View {
        Group {
            PreviewScreen {
                HomeCard {
                    DeviceIdentityView(info: HomeFixtures.charging)
                    DownloadProgressView(transfer: HomeFixtures.transfer)
                    Button("Stop Sync") {}.cardAction()
                }
            }
            .previewDisplayName("Syncing")

            PreviewScreen {
                HomeCard {
                    DeviceIdentityView(info: HomeFixtures.identity)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("All recordings are synced").font(.subheadline)
                        Text("Synced 2 min ago").font(.footnote).foregroundColor(.secondary)
                    }
                    Button(Copy.Home.syncNow) {}.cardAction(prominent: true)
                }
            }
            .previewDisplayName("Idle")

            PreviewScreen {
                HomeCard {
                    DeviceIdentityView(info: HomeFixtures.charging)
                    CardStatusLine(icon: .spinner, text: "Looking for device…")
                    Button("Stop Sync") {}.cardAction()
                }
            }
            .previewDisplayName("Looking for device")

            PreviewScreen {
                HomeCard {
                    DeviceIdentityView(info: HomeFixtures.charging)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("All recordings are synced").font(.subheadline)
                        Text("Synced just now").font(.footnote).foregroundColor(.secondary)
                    }
                    Button(Copy.Home.syncNow) {}.cardAction(prominent: true)
                }
            }
            .previewDisplayName("Charging")

            PreviewScreen(showsSettings: false) {
                VStack(alignment: .leading, spacing: HomeSurface.spacing) {
                    HomeCard {
                        DeviceIdentityView(info: HomeFixtures.charging, showsMetrics: true, showsStorage: false)
                        CardStatusLine(icon: .symbol("lock", .secondary), text: Copy.Limited.title)
                        Button(Copy.Pairing.pair) {}.cardAction(prominent: true)
                    }
                    Text("Release Device")
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(HomeSurface.card)
                        .clipShape(RoundedRectangle(cornerRadius: HomeSurface.radius, style: .continuous))
                }
            }
            .previewDisplayName("Locked")

            PreviewScreen {
                HomeCard {
                    DeviceIdentityView(info: HomeFixtures.charging)
                    CardStatusLine(icon: .symbol("antenna.radiowaves.left.and.right.slash", .secondary),
                                   text: "AI Note-B20E isn't nearby",
                                   detail: "Another device may be connected to it.")
                    Button("Search Again") {}.cardAction()
                }
            }
            .previewDisplayName("Offline")

            PreviewScreen {
                HomeCard {
                    DeviceIdentityView(info: HomeFixtures.identity)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("All recordings are synced").font(.subheadline)
                        Text("Synced 2 min ago").font(.footnote).foregroundColor(.secondary)
                    }
                    Button(Copy.Home.syncNow) {}.cardAction(prominent: true)
                    UpdateNoticeRow(notice: FirmwareNotice(text: "Update available", required: false), open: {})
                }
            }
            .previewDisplayName("Update available")
        }
        .previewLayout(.fixed(width: 390, height: 844))
    }
}
#endif
