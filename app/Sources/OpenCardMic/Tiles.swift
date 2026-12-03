import SwiftUI

enum TileIcon {
    case device
    case spinner
    case symbol(String)
    case errorSymbol
}

/// A status in grouped-list rows: the icon with the title and line as one row, the actions as ordinary button rows.
struct RecoveryTile<Actions: View>: View {
    var icon: TileIcon
    var title: String
    var line: String?
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        Group {
            HStack(spacing: 12) {
                iconView
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    if let line = line {
                        Text(line)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            actions()
        }
    }

    @ViewBuilder
    private var iconView: some View {
        switch icon {
        case .device:
            DeviceGlyph(width: 28, height: 21)
        case .spinner:
            ProgressView()
        case .symbol(let name):
            Image(systemName: name)
                .imageScale(.large)
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
        case .errorSymbol:
            Image(systemName: "exclamationmark.circle")
                .imageScale(.large)
                .foregroundColor(.red)
                .accessibilityHidden(true)
        }
    }
}

struct AddingTile: View {
    @ObservedObject var controller: SyncController
    var phase: AddPhase

    var body: some View {
        switch phase {
        case .scanning, .candidates:
            RecoveryTile(icon: .spinner, title: "Looking for devices…", line: nil) {
                cancelButton
            }
        case .connecting:
            RecoveryTile(icon: .spinner, title: Copy.Link.connecting, line: nil) {
                cancelButton
            }
        case .noneFound:
            RecoveryTile(icon: .device, title: "No devices found", line: nil) {
                searchAgainButton
                cancelButton
            }
        case .error(let message):
            RecoveryTile(icon: .errorSymbol, title: "Couldn't connect to device", line: message) {
                searchAgainButton
                cancelButton
            }
        }
    }

    private var searchAgainButton: some View {
        Button("Search Again") { controller.startAddCard() }
    }

    private var cancelButton: some View {
        Button("Cancel") { controller.cancelAddCard() }
    }
}

struct ServerBanner: View {
    var kind: BannerKind
    @ObservedObject var controller: SyncController
    var openSetup: () -> Void

    private var retryDisabled: Bool {
        return controller.running || controller.addPhase != nil
    }

    var body: some View {
        switch kind {
        case .connectServer:
            Button { openSetup() } label: {
                Label("Connect Server", systemImage: "qrcode")
            }
        case .wrongKey:
            Label("Wrong server key", systemImage: "key")
                .foregroundColor(.red)
            Button("Change Server") { openSetup() }
                .accessibilityHint("Opens server setup")
        case .waiting(let count):
            Label(HomeLogic.waitingText(count), systemImage: "externaldrive")
            Button("Retry") { controller.retryUploads() }
                .disabled(retryDisabled)
        case .unavailable:
            Label("Server unavailable", systemImage: "externaldrive")
            Button("Retry") { controller.recheckServer() }
                .disabled(retryDisabled)
        case .checking:
            HStack(spacing: 10) {
                ProgressView()
                Text("Checking server…").foregroundColor(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
    }
}
