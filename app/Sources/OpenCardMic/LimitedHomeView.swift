import SwiftUI

/// Home while the device is locked: the same device card in its locked state, not a different screen vocabulary. Only
/// the device name and battery, Pair, Release and Forget exist here. Settings, sync, recordings, updates and
/// diagnostics are not reachable, and the controller refuses those commands too. It is content for Home's one
/// scroll owner, not a scroller itself.
struct LimitedHomeView: View {
    @ObservedObject var controller: SyncController
    @State private var forgetTarget: PairedCard?

    var body: some View {
        VStack(alignment: .leading, spacing: HomeSurface.spacing) {
            HomeCard {
                identity
                    .padding(.bottom, 5)
                CardStatusLine(icon: .symbol("lock", .secondary), text: Copy.Limited.title)
                    .accessibilityAddTraits(.isHeader)
                Button(Copy.Pairing.pair) { controller.presentPairing() }
                    .cardAction(prominent: true)
            }
            // Two separate rows, 10 pt apart, 24 pt below the card (16 + 8).
            VStack(spacing: 10) {
                Button(Copy.Limited.release) {
                    if let serial = controller.selectedSerial { controller.releaseCard(serial) }
                }
                .buttonStyle(LimitedRowStyle(color: .primary))
                Button(Copy.Limited.forget, role: .destructive) {
                    forgetTarget = controller.selectedCard
                }
                .buttonStyle(LimitedRowStyle(color: BoardColor.destructive))
                .disabled(!(controller.selectedSerial.map { controller.canForget($0) } ?? false))
            }
            .padding(.top, 8)
        }
        .forgetDeviceDialog(controller: controller, target: $forgetTarget, onForgotten: {})
    }

    private var identity: some View {
        DeviceIdentityView(info: DeviceIdentityInfo(controller: controller), showsMetrics: true, showsStorage: false)
    }
}

/// A recovery row of the locked Home: its own 15 pt rounded surface, at least 48 pt tall, text in the given colour.
struct LimitedRowStyle: ButtonStyle {
    var color: Color
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body)
            .foregroundColor(color)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
            .background(HomeSurface.card)
            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            .opacity(!enabled ? 0.5 : (configuration.isPressed ? 0.7 : 1))
            .contentShape(Rectangle())
    }
}
