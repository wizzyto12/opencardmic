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
    }
}

/// The page behind Home's single scroll owner and the surface of its cards.
enum HomeSurface {
    static let page = Color(uiColor: .systemGroupedBackground)
    static let card = Color(uiColor: .secondarySystemGroupedBackground)
    static let radius: CGFloat = 16
    static let pagePadding: CGFloat = 16
    static let spacing: CGFloat = 16
}

/// A rounded card whose height is whatever its content needs: no fixed heights, no scrolling inside it.
struct HomeCard<Content: View>: View {
    var spacing: CGFloat = 14
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(HomeSurface.card)
            .clipShape(RoundedRectangle(cornerRadius: HomeSurface.radius, style: .continuous))
    }
}

/// The device as one object: its coloured card art, name, battery and storage. The metrics are only passed when they
/// are a live reading; otherwise the identity is name and art alone.
struct DeviceIdentityView: View {
    @ObservedObject var controller: SyncController
    var metrics: Bool = true
    var showsStorage: Bool = true
    var artHeight: CGFloat = 64

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            CardArt(color: controller.selectedColor, height: artHeight)
            VStack(alignment: .leading, spacing: 4) {
                Text(controller.selectedCard?.name ?? "")
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                if metrics {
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
        if let level = controller.selectedMeta?.battery {
            let meta = controller.selectedMeta
            let indicator = ChargeIndicator.make(charging: meta?.charging, usb: meta?.usb, at: meta?.batteryAt, now: Date())
            BatteryReadout(battery: level, indicator: indicator)
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private var storage: some View {
        if let snap = controller.selectedMeta?.storage {
            Label(Fmt.storageCompact(snap.info), systemImage: "externaldrive")
                .font(.subheadline)
                .foregroundColor(snap.info.isLow ? .orange : .secondary)
                .accessibilityLabel("Device storage: \(Fmt.storageFreeText(snap.info))")
        }
    }
}

/// The card's action area: full-width native buttons; the primary one is prominent.
struct CardActionStyle: ViewModifier {
    var prominent: Bool

    func body(content: Content) -> some View {
        if prominent {
            content.buttonStyle(.borderedProminent).controlSize(.large).frame(maxWidth: .infinity)
        } else {
            content.buttonStyle(.bordered).controlSize(.large).frame(maxWidth: .infinity)
        }
    }
}

extension View {
    func cardAction(prominent: Bool = false) -> some View {
        modifier(CardActionStyle(prominent: prominent))
    }
}

/// A status line in the card: optional icon or spinner with wrapping text.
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
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            switch icon {
            case .none: EmptyView()
            case .spinner: ProgressView()
            case .symbol(let name, let color):
                Image(systemName: name).foregroundColor(color).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(text)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = detail {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}
