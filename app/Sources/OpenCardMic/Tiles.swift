import SwiftUI

enum TileIcon {
    case device
    case spinner
    case symbol(String)
    case errorSymbol
}

/// A recovery or empty state of the device card. When a device is known its identity stays as the anchor and only the
/// status and actions change; with no device it is an honest empty state with no invented values.
struct RecoveryTile<Actions: View>: View {
    @ObservedObject var controller: SyncController
    var icon: TileIcon
    var title: String
    var line: String?
    var showsIdentity: Bool = true
    /// Battery and storage under the name (cached values, as on the board); name and art only when false.
    var showsMetrics: Bool = false
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HomeCard {
            if showsIdentity, controller.selectedCard != nil {
                DeviceIdentityView(info: DeviceIdentityInfo(controller: controller), showsMetrics: showsMetrics)
                    .padding(.bottom, 5)
                CardStatusLine(icon: statusIcon, text: title, detail: line)
            } else {
                HStack(alignment: .center, spacing: 14) {
                    if case .device = icon { CardArt(color: nil, height: 80, tilted: true) }
                    CardStatusLine(icon: otherIcon, text: title, detail: line)
                }
            }
            actions()
        }
    }

    private var statusIcon: CardStatusLine.Icon {
        switch icon {
        case .device: return .none
        case .spinner: return .spinner
        case .symbol(let name): return .symbol(name, .secondary)
        case .errorSymbol: return .symbol("exclamationmark.circle", .red)
        }
    }

    private var otherIcon: CardStatusLine.Icon {
        switch icon {
        case .device: return .none
        default: return statusIcon
        }
    }
}

struct AddingTile: View {
    @ObservedObject var controller: SyncController
    var phase: AddPhase

    var body: some View {
        switch phase {
        case .scanning, .candidates:
            RecoveryTile(controller: controller, icon: .spinner, title: "Looking for devices…", line: nil,
                         showsIdentity: false) {
                cancelButton
            }
        case .connecting:
            RecoveryTile(controller: controller, icon: .spinner, title: Copy.Link.connecting, line: nil,
                         showsIdentity: false) {
                cancelButton
            }
        case .noneFound:
            RecoveryTile(controller: controller, icon: .device, title: "No devices found", line: nil,
                         showsIdentity: false) {
                searchAgainButton
                cancelButton
            }
        case .error(let message):
            RecoveryTile(controller: controller, icon: .errorSymbol, title: "Couldn't connect to device",
                         line: message, showsIdentity: false) {
                searchAgainButton
                cancelButton
            }
        }
    }

    private var searchAgainButton: some View {
        Button("Search Again") { controller.startAddCard() }.cardAction()
    }

    private var cancelButton: some View {
        Button("Cancel") { controller.cancelAddCard() }.cardAction()
    }
}

/// The banner's action: plain pale-blue text with a full 44 pt hit area, not a filled control.
struct BannerLinkStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.medium))
            .foregroundColor(BoardColor.link)
            .padding(.horizontal, 6)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .opacity(!enabled ? 0.5 : (configuration.isPressed ? 0.6 : 1))
    }
}

/// One compact contextual status with its action. It sits below the device and never outranks it.
struct ServerBanner: View {
    var kind: BannerKind
    @ObservedObject var controller: SyncController
    var openSetup: () -> Void

    private var retryDisabled: Bool {
        return controller.running || controller.addPhase != nil
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 15)
        .padding(.vertical, 4)
        .frame(minHeight: 48)
        .background(HomeSurface.card)
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    @ViewBuilder
    private var content: some View {
        switch kind {
        case .connectServer:
            Label("Connect Server", systemImage: "qrcode")
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Connect") { openSetup() }
                .buttonStyle(BannerLinkStyle())
                .accessibilityLabel("Connect Server")
                .accessibilityHint("Opens server setup")
        case .wrongKey:
            Label("Wrong server key", systemImage: "key")
                .foregroundColor(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Change Server") { openSetup() }
                .buttonStyle(BannerLinkStyle())
                .accessibilityHint("Opens server setup")
        case .waiting(let count):
            Label(HomeLogic.waitingText(count), systemImage: "externaldrive")
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Retry") { controller.retryUploads() }
                .buttonStyle(BannerLinkStyle())
                .disabled(retryDisabled)
        case .unavailable:
            Label("Server unavailable", systemImage: "externaldrive")
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Retry") { controller.recheckServer() }
                .buttonStyle(BannerLinkStyle())
                .disabled(retryDisabled)
        case .checking:
            ProgressView()
            Text("Checking server…")
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
