import SwiftUI

struct DeviceGlyph: View {
    var width: CGFloat = 58
    var height: CGFloat = 44

    var body: some View {
        ZStack {
            Image(systemName: "rectangle")
                .resizable()
                .frame(width: width, height: height)
            Image(systemName: "waveform")
                .font(.system(size: height * 0.42, weight: .regular))
        }
        .foregroundColor(.primary)
        .frame(width: width, height: height)
        .accessibilityHidden(true)
    }
}

struct ForgetDeviceDialog: ViewModifier {
    @ObservedObject var controller: SyncController
    @Binding var target: PairedCard?
    var onForgotten: () -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog("Forget This Device?",
                                   isPresented: Binding(get: { target != nil },
                                                        set: { if !$0 { target = nil } }),
                                   titleVisibility: .visible,
                                   presenting: target) { card in
            Button("Forget", role: .destructive) {
                if controller.canForget(card.serial) && controller.forgetCard(card.serial) {
                    onForgotten()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { card in
            Text("\(card.name)\nSN \(card.serial)")
        }
    }
}

extension View {
    func forgetDeviceDialog(controller: SyncController,
                            target: Binding<PairedCard?>,
                            onForgotten: @escaping () -> Void) -> some View {
        modifier(ForgetDeviceDialog(controller: controller, target: target, onForgotten: onForgotten))
    }
}

/// Battery level with the system battery glyph. While charging the glyph is green and breathes softly (still with Reduce
/// Motion); the word "Charging" is not written, only "On USB" when that applies.
struct BatteryReadout: View {
    var battery: Int
    var indicator: ChargeIndicator?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    private var charging: Bool { return indicator?.charging == true }

    var body: some View {
        HStack(spacing: 6) {
            Label {
                Text("\(battery)%")
            } icon: {
                Image(systemName: indicator?.symbol ?? ChargeIndicator.plainSymbol)
                    .foregroundColor(charging ? .green : .secondary)
                    .opacity(charging && dim && !reduceMotion ? 0.55 : 1)
            }
            if let text = indicator?.visibleText { Text(text) }
        }
        .onAppear { startBreathing() }
        .onChange(of: charging) { _ in startBreathing() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Battery \(battery) percent\(indicator.map { ", " + $0.spokenText } ?? "")")
    }

    private func startBreathing() {
        guard charging, !reduceMotion else { dim = false; return }
        dim = false
        withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) { dim = true }
    }
}
