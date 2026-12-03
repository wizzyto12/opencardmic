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
                VStack(alignment: .leading, spacing: 22) {
                    identity
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: "lock")
                                .font(.title3)
                                .foregroundColor(.secondary)
                                .accessibilityHidden(true)
                            Text(Copy.Limited.title)
                                .font(.title3.weight(.semibold))
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isHeader)
                        Text(Copy.Limited.body)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    PrimaryActionButton(title: Copy.Pairing.pair) { controller.presentPairing() }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .heroSurface()
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
            Section {
                Button(Copy.Limited.release) {
                    if let serial = controller.selectedSerial { controller.releaseCard(serial) }
                }
                .frame(minHeight: 44)
                Button(Copy.Limited.forget, role: .destructive) {
                    forgetTarget = controller.selectedCard
                }
                .frame(minHeight: 44)
                .disabled(!(controller.selectedSerial.map { controller.canForget($0) } ?? false))
            } footer: {
                Text(Copy.Limited.footer)
            }
        }
        .listStyle(.insetGrouped)
        .forgetDeviceDialog(controller: controller, target: $forgetTarget, onForgotten: {})
    }

    private var identity: some View {
        HStack(spacing: 13) {
            DeviceGlyph()
            VStack(alignment: .leading, spacing: 3) {
                Text(controller.selectedCard?.name ?? "")
                    .font(.headline)
                if let battery = controller.selectedMeta?.battery {
                    let meta = controller.selectedMeta
                    let indicator = ChargeIndicator.make(charging: meta?.charging, usb: meta?.usb, at: meta?.batteryAt, now: Date())
                    HStack(spacing: 6) {
                        Label("\(battery)%", systemImage: indicator?.symbol ?? ChargeIndicator.plainSymbol)
                        if let indicator = indicator { Text(indicator.text) }
                    }
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Battery \(battery) percent\(indicator.map { ", " + $0.text.lowercased() } ?? "")")
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}
