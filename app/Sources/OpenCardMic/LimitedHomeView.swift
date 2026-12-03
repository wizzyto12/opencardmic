import SwiftUI

/// Home while the device is locked: a separate, limited screen, not a banner above the normal one. Only the device
/// name and battery, Pair, Release and Forget exist here. Settings, sync, recordings, updates and diagnostics are
/// not reachable, and the controller refuses those commands too.
struct LimitedHomeView: View {
    @ObservedObject var controller: SyncController
    @State private var forgetTarget: PairedCard?

    var body: some View {
        List {
            Section {
                identity
                Label(Copy.Limited.title, systemImage: "lock")
                    .accessibilityAddTraits(.isHeader)
                Button(Copy.Pairing.pair) { controller.presentPairing() }
            }
            Section {
                Button(Copy.Limited.release) {
                    if let serial = controller.selectedSerial { controller.releaseCard(serial) }
                }
            } footer: {
                Text(Copy.Limited.footer)
            }
            Section {
                Button(Copy.Limited.forget, role: .destructive) {
                    forgetTarget = controller.selectedCard
                }
                .disabled(!(controller.selectedSerial.map { controller.canForget($0) } ?? false))
            }
        }
        .listStyle(.insetGrouped)
        .forgetDeviceDialog(controller: controller, target: $forgetTarget, onForgotten: {})
    }

    private var identity: some View {
        HStack(spacing: 12) {
            CardArt(color: controller.selectedColor, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(controller.selectedCard?.name ?? "")
                if let battery = controller.selectedMeta?.battery {
                    let meta = controller.selectedMeta
                    let indicator = ChargeIndicator.make(charging: meta?.charging, usb: meta?.usb, at: meta?.batteryAt, now: Date())
                    BatteryReadout(battery: battery, indicator: indicator)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}
