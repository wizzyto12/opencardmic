import SwiftUI
import UIKit

/// The board's explicit dark-mode tokens next to the system colour each one replaces in light mode.
enum BoardColor {
    private static func dynamic(dark: UInt32, light: UIColor) -> Color {
        return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : light })
    }
    /// Text-only actions, links, progress fills (#8BBCFF; 7.2:1 on #2C2C2E where the system blue measured 3.82:1).
    static let link = dynamic(dark: 0x8BBCFF, light: .systemBlue)
    /// Destructive text (#FF9698).
    static let destructive = dynamic(dark: 0xFF9698, light: .systemRed)
    /// Captions and quiet labels (#B6B6BF).
    static let secondaryText = dynamic(dark: 0xB6B6BF, light: .secondaryLabel)
    /// Success marks (#73E19B).
    static let success = dynamic(dark: 0x73E19B, light: .systemGreen)
    /// Gray secondary button and the gear (#3A3B41).
    static let secondaryButton = dynamic(dark: 0x3A3B41, light: .systemGray4)
    /// Row hairlines (#3A3A40) and the update notice divider (#45454C).
    static let separator = dynamic(dark: 0x3A3A40, light: .separator)
    static let divider = dynamic(dark: 0x45454C, light: .separator)
    /// Progress track (#62626A).
    static let track = dynamic(dark: 0x62626A, light: .systemGray5)
    /// Server tile (#33343A), callout (#303035), field fill (#2C2C31) and border (#73737D).
    static let tile = dynamic(dark: 0x33343A, light: .systemGray5)
    static let callout = dynamic(dark: 0x303035, light: .systemGray5)
    static let fieldFill = dynamic(dark: 0x2C2C31, light: .secondarySystemGroupedBackground)
    static let fieldBorder = dynamic(dark: 0x73737D, light: .separator)
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// One-pixel hairline in a board colour.
struct Hairline: View {
    var color: Color = BoardColor.separator
    @Environment(\.displayScale) private var scale
    var body: some View { Rectangle().fill(color).frame(height: 1 / max(scale, 1)) }
}

/// The board's progress bar: a 5 pt capsule track with a pale-blue fill. Determinate only; unknown progress uses
/// `IndeterminateBar` so an empty track never reads as "done" or "stuck".
struct BoardProgressBar: View {
    var value: Double
    var fill: Color = BoardColor.link

    var body: some View {
        GeometryReader { g in
            let v = min(1, max(0, value.isFinite ? value : 0))
            ZStack(alignment: .leading) {
                Capsule().fill(BoardColor.track)
                Capsule().fill(fill).frame(width: g.size.width * v)
            }
        }
        .frame(height: 5)
    }
}

/// A moving segment on the same 5 pt track for work whose progress cannot be measured. Reduce Motion: a still, half-filled
/// segment is wrong (it would suggest a value), so a small spinner stands in.
struct IndeterminateBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 5)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
                GeometryReader { g in
                    let t = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                    let seg = g.size.width * 0.3
                    ZStack(alignment: .leading) {
                        Capsule().fill(BoardColor.track)
                        Capsule().fill(BoardColor.link)
                            .frame(width: seg)
                            .offset(x: (g.size.width + seg) * t - seg)
                    }
                    .clipShape(Capsule())
                }
            }
            .frame(height: 5)
        }
    }
}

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
    static let button = BoardColor.secondaryButton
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
            .padding(.bottom, 16)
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

/// Home's header row: the title and the round gray settings button (the system bar is hidden on Home). At accessibility
/// sizes the button gets its own row and the brand the full width, so a word never breaks and no control is squeezed.
struct HomeTitleRow: View {
    var showsSettings: Bool
    var settingsDisabled: Bool
    var openSettings: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    if showsSettings { gear.frame(maxWidth: .infinity, alignment: .trailing) }
                    brand
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    brand
                    Spacer(minLength: 8)
                    if showsSettings { gear }
                }
            }
        }
        .padding(.horizontal, 4)
    }

    /// One line when it fits; otherwise a deliberate break between the two halves of the name, never inside a word.
    private var brand: some View {
        ViewThatFits(in: .horizontal) {
            Text("OpenCardMic")
                .font(.title.weight(.bold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: true)
            VStack(alignment: .leading, spacing: 0) {
                Text("OpenCard")
                Text("Mic")
            }
            .font(.title.weight(.bold))
            .lineLimit(1)
            .minimumScaleFactor(0.6)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("OpenCardMic")
        .accessibilityAddTraits(.isHeader)
    }

    private var gear: some View {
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

/// What the device identity shows. A value, so the card can be previewed and tested without a controller.
struct DeviceIdentityInfo: Equatable {
    var name: String
    var color: CardColor?
    var battery: Int?
    var indicator: ChargeIndicator?
    var storage: StorageInfo?
    var recording: LiveRecording?
}

/// The device as one object: its tilted coloured card art (120 pt, 90 pt at accessibility sizes), name, battery and
/// storage. The art reserves only its own box, so the 16 pt gap is the real gap. At accessibility sizes the text goes
/// below the art when it does not fit beside it, and wraps only at word breaks.
struct DeviceIdentityView: View {
    var info: DeviceIdentityInfo
    var showsMetrics: Bool = true
    var showsStorage: Bool = true
    @Environment(\.dynamicTypeSize) private var typeSize

    private var art: some View {
        CardArt(color: info.color, height: ArtMetrics.heroHeight(accessibility: typeSize.isAccessibilitySize), tilted: true)
    }

    private var texts: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(info.name)
                .boardFont(18, .semibold, relativeTo: .headline)
                .fixedSize(horizontal: false, vertical: true)
            if showsMetrics {
                battery
                recording
                if showsStorage { storage }
            }
        }
    }

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 16) {
                        art
                        texts
                        Spacer(minLength: 0)
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        art
                        texts.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 16) {
                    art
                    texts
                    Spacer(minLength: 0)
                }
            }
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
    private var recording: some View {
        if let r = info.recording {
            HStack(spacing: 6) {
                Image(systemName: "circle.fill")
                    .font(.system(size: 8))
                    .foregroundColor(r.state == .recording ? .red : .secondary)
                    .accessibilityHidden(true)
                Text(r.state == .recording ? Copy.Record.recording : Copy.Record.paused)
                if r.state == .recording, let start = r.startedAt {
                    Text(start, style: .timer).monospacedDigit()
                }
            }
            .font(.footnote)
            .foregroundColor(.secondary)
            .accessibilityElement(children: .combine)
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
                  storage: meta?.storage?.info,
                  recording: controller.selectedSerial.flatMap { controller.liveRecording[$0] })
    }
}

/// The card's buttons: full width, 13 pt radius, semibold, at least 44 pt tall (13 pt vertical padding more at accessibility
/// sizes so a large label keeps room). The primary action is blue, every other
/// action the gray fill of the board.
struct CardButtonStyle: ButtonStyle {
    var prominent: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.dynamicTypeSize) private var typeSize

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundColor(prominent ? .white : .primary)
            .multilineTextAlignment(.center)
            .padding(.vertical, typeSize.isAccessibilitySize ? 13 : 0)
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
    /// The icon's slot scales with the text, so a larger symbol never runs into the line next to it.
    @ScaledMetric(relativeTo: .subheadline) private var slotWidth: CGFloat = 18
    @ScaledMetric(relativeTo: .subheadline) private var slotHeight: CGFloat = 20

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            switch icon {
            case .none: EmptyView()
            case .spinner:
                ProgressView().controlSize(.small).frame(width: slotWidth, height: slotHeight)
            case .symbol(let name, let color):
                Image(systemName: name)
                    .font(.subheadline)
                    .foregroundColor(color)
                    .frame(width: slotWidth, height: slotHeight)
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
            Hairline(color: BoardColor.divider)
                .padding(.top, -2)
            Button(action: open) {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(notice.text)
                            .foregroundColor(notice.required ? .orange : BoardColor.link)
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
