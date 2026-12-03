import SwiftUI

/// Home-only strings in one place (kept out of Copy.swift so the parallel redesign lanes do not collide there).
extension Copy {
    enum Home {
        static let downloading = "Downloading from device"
        static let measuring = "Measuring speed…"
        static let syncNow = "Sync Now"
        static let updateRequiredWhy = "Sync is unavailable until the device is updated."
        static let updateOpens = "Opens Device Update"
        static let lockedStatus = "Pair to continue"
        static let settings = "Settings"
    }
}

/// The page behind Home's single scroll owner and the surface of its cards (sizes from the approved board).
enum HomeSurface {
    static let page = Color(uiColor: .systemGroupedBackground)
    static let card = Color(uiColor: .secondarySystemGroupedBackground)
    /// The recordings list and small status rows.
    static let radius: CGFloat = 20
    /// The device card.
    static let cardRadius: CGFloat = 26
    static let pagePadding: CGFloat = 16
    static let spacing: CGFloat = 16
    /// Gray fill of the secondary card button and the gear (≈ #3a3b41 / #222225 in dark mode).
    static let button = Color(uiColor: .systemGray4)
    static let primary = Color(red: 8 / 255, green: 98 / 255, blue: 201 / 255)
}

/// The device card: a soft diagonal gradient in dark mode, the grouped surface in light. Its height is whatever its
/// content needs: no fixed heights, no scrolling inside it.
struct HomeCard<Content: View>: View {
    var spacing: CGFloat = 16
    @ViewBuilder var content: () -> Content
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: spacing, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 22)
            .padding(.horizontal, 20)
            .padding(.bottom, 18)
            .background(background)
            .clipShape(RoundedRectangle(cornerRadius: HomeSurface.cardRadius, style: .continuous))
    }

    @ViewBuilder
    private var background: some View {
        if scheme == .dark {
            LinearGradient(colors: [Color(red: 0x2c / 255, green: 0x2d / 255, blue: 0x31 / 255),
                                    Color(red: 0x1c / 255, green: 0x1c / 255, blue: 0x1f / 255)],
                           startPoint: UnitPoint(x: 0.1, y: 0), endPoint: UnitPoint(x: 0.7, y: 1))
        } else {
            HomeSurface.card
        }
    }
}

/// Home's header row: the title and the round gray settings button on one line (the system bar is hidden on Home).
struct HomeTitleRow: View {
    var showsSettings: Bool
    var settingsDisabled: Bool
    var openSettings: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text("OpenCardMic")
                .font(.title.weight(.bold))
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if showsSettings {
                Button(action: openSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 20, weight: .regular))
                        .foregroundColor(.primary)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(HomeSurface.card))
                }
                .buttonStyle(.plain)
                .disabled(settingsDisabled)
                .opacity(settingsDisabled ? 0.5 : 1)
                .accessibilityLabel(Copy.Home.settings)
            }
        }
        .padding(.horizontal, 4)
    }
}

/// What the device identity shows. A value, so the card can be previewed and tested without a controller.
struct DeviceIdentityInfo: Equatable {
    var name: String
    var color: CardColor?
    var battery: Int?
    var indicator: ChargeIndicator?
    var storage: StorageInfo?
}

/// The device as one object: its tilted coloured card art, name, battery and storage in the board's compact scale.
struct DeviceIdentityView: View {
    var info: DeviceIdentityInfo
    var showsMetrics: Bool = true
    var showsStorage: Bool = true

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            CardArt(color: info.color, height: 100, tilted: true)
            VStack(alignment: .leading, spacing: 6) {
                Text(info.name)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                if showsMetrics {
                    battery
                    if showsStorage { storage }
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var battery: some View {
        if let level = info.battery {
            BatteryReadout(battery: level, indicator: info.indicator)
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private var storage: some View {
        if let snap = info.storage {
            Text(Fmt.storageCompact(snap))
                .font(.footnote)
                .foregroundColor(snap.isLow ? .orange : .secondary)
                .accessibilityLabel("Device storage: \(Fmt.storageFreeText(snap))")
        }
    }
}

extension DeviceIdentityInfo {
    @MainActor
    init(controller: SyncController) {
        let meta = controller.selectedMeta
        self.init(name: controller.selectedCard?.name ?? "",
                  color: controller.selectedColor,
                  battery: meta?.battery,
                  indicator: meta?.battery == nil ? nil
                      : ChargeIndicator.make(charging: meta?.charging, usb: meta?.usb, at: meta?.batteryAt, now: Date()),
                  storage: meta?.storage?.info)
    }
}

/// The card's buttons: full width, 13 pt radius, semibold, at least 44 pt tall. The primary action is blue, every other
/// action the gray fill of the board.
struct CardButtonStyle: ButtonStyle {
    var prominent: Bool
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundColor(prominent ? .white : .primary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, 14)
            .background(prominent ? HomeSurface.primary : HomeSurface.button)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .opacity(!enabled ? 0.5 : (configuration.isPressed ? 0.85 : 1))
            .contentShape(Rectangle())
    }
}

extension View {
    func cardAction(prominent: Bool = false) -> some View {
        buttonStyle(CardButtonStyle(prominent: prominent))
    }
}

/// A status line in the card: an optional icon or small spinner and wrapping text on one line, centred together.
struct CardStatusLine: View {
    enum Icon {
        case none
        case spinner
        case symbol(String, Color)
    }

    var icon: Icon = .none
    var text: String
    var detail: String?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            switch icon {
            case .none: EmptyView()
            case .spinner:
                ProgressView().controlSize(.small).frame(width: 18, height: 20)
            case .symbol(let name, let color):
                Image(systemName: name)
                    .font(.subheadline)
                    .foregroundColor(color)
                    .frame(width: 18, height: 20)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(text)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The update notice attached to the card: a hairline and one tappable line. A required update says why sync is off.
struct UpdateNoticeRow: View {
    var notice: FirmwareNotice
    var open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            Button(action: open) {
                HStack(alignment: .center, spacing: 8) {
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
                .font(.subheadline)
                .padding(.top, 8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Copy.Home.updateOpens)
        }
    }
}
