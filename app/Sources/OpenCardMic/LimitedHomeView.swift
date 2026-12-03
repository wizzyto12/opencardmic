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
                CardStatusLine(icon: .symbol("lock", .secondary), text: Copy.Limited.title)
                    .accessibilityAddTraits(.isHeader)
                Button(Copy.Pairing.pair) { controller.presentPairing() }
                    .cardAction(prominent: true)
            }
            VStack(alignment: .leading, spacing: 8) {
                VStack(spacing: 0) {
                    Button(Copy.Limited.release) {
                        if let serial = controller.selectedSerial { controller.releaseCard(serial) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 48)
                    Divider().padding(.leading, 16)
                    Button(Copy.Limited.forget, role: .destructive) {
                        forgetTarget = controller.selectedCard
                    }
                    .disabled(!(controller.selectedSerial.map { controller.canForget($0) } ?? false))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 48)
                }
                .background(HomeSurface.card)
                .clipShape(RoundedRectangle(cornerRadius: HomeSurface.radius, style: .continuous))
                Text(Copy.Limited.footer)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 16)
            }
        }
        .forgetDeviceDialog(controller: controller, target: $forgetTarget, onForgotten: {})
    }

    private var identity: some View {
        DeviceIdentityView(info: DeviceIdentityInfo(controller: controller), showsMetrics: true, showsStorage: false)
    }
}
