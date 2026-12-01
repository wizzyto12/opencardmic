import SwiftUI

enum TileIcon {
    case device
    case spinner
    case symbol(String)
    case errorSymbol
}

struct TileProminentStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundColor(.white)
            .frame(maxWidth: .infinity, minHeight: 49)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.blue)
            )
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
    }
}

struct TileSecondaryStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundColor(.blue)
            .frame(maxWidth: .infinity, minHeight: 44)
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
    }
}

struct RecoveryTile<Actions: View>: View {
    var icon: TileIcon
    var title: String
    var line: String?
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        VStack(spacing: 16) {
            iconView
            VStack(spacing: 8) {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                if let line = line {
                    Text(line)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            actions()
        }
        .padding(22)
        .frame(maxWidth: .infinity)
        .heroSurface()
    }

    @ViewBuilder
    private var iconView: some View {
        switch icon {
        case .device:
            DeviceGlyph()
        case .spinner:
            ProgressView()
        case .symbol(let name):
            Image(systemName: name)
                .font(.largeTitle)
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
        case .errorSymbol:
            Image(systemName: "exclamationmark.circle")
                .font(.largeTitle)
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
            RecoveryTile(icon: .spinner, title: "Connecting…", line: nil) {
                cancelButton
            }
        case .noneFound:
            RecoveryTile(icon: .device, title: "No devices found", line: nil) {
                VStack(spacing: 4) {
                    searchAgainButton
                    cancelButton
                }
            }
        case .error(let message):
            RecoveryTile(icon: .errorSymbol, title: "Couldn't connect to device", line: message) {
                VStack(spacing: 4) {
                    searchAgainButton
                    cancelButton
                }
            }
        }
    }

    private var searchAgainButton: some View {
        Button("Search Again") { controller.startAddCard() }
            .buttonStyle(TileProminentStyle())
    }

    private var cancelButton: some View {
        Button("Cancel") { controller.cancelAddCard() }
            .buttonStyle(TileSecondaryStyle())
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
                bannerLabel(icon: "qrcode", text: "Connect Server", tint: .primary)
            }
            .buttonStyle(.plain)
        case .wrongKey:
            Button { openSetup() } label: {
                ViewThatFits {
                    HStack(spacing: 10) {
                        Image(systemName: "key").foregroundColor(.red).accessibilityHidden(true)
                        Text("Wrong server key").font(.subheadline)
                        Spacer(minLength: 8)
                        Text("Change Server").font(.subheadline).foregroundColor(.blue)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 10) {
                            Image(systemName: "key").foregroundColor(.red).accessibilityHidden(true)
                            Text("Wrong server key").font(.subheadline)
                        }
                        Text("Change Server").font(.subheadline).foregroundColor(.blue)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens server setup")
        case .waiting(let count):
            retryRow(text: HomeLogic.waitingText(count)) { controller.retryUploads() }
        case .unavailable:
            retryRow(text: "Server unavailable") { controller.recheckServer() }
        case .checking:
            HStack(spacing: 10) {
                ProgressView()
                Text("Checking server…").font(.subheadline)
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
        }
    }

    private func bannerLabel(icon: String, text: String, tint: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundColor(tint)
                .accessibilityHidden(true)
            Text(text).font(.subheadline)
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private func retryRow(text: String, action: @escaping () -> Void) -> some View {
        ViewThatFits {
            HStack(spacing: 10) {
                Image(systemName: "externaldrive").foregroundColor(.secondary).accessibilityHidden(true)
                Text(text).font(.subheadline)
                Spacer(minLength: 8)
                retryButton(action)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Image(systemName: "externaldrive").foregroundColor(.secondary).accessibilityHidden(true)
                    Text(text).font(.subheadline)
                }
                retryButton(action)
            }
        }
        .frame(minHeight: 44)
    }

    private func retryButton(_ action: @escaping () -> Void) -> some View {
        Button("Retry", action: action)
            .buttonStyle(.borderless)
            .font(.subheadline.weight(.semibold))
            .frame(minHeight: 44)
            .disabled(retryDisabled)
    }
}
