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

struct ProgressRing: View {
    var value: Double
    var size: CGFloat = 22

    var body: some View {
        let clamped = min(1, max(0, value.isFinite ? value : 0))
        ZStack {
            Circle()
                .stroke(Color.secondary.opacity(0.25), lineWidth: 2)
            Circle()
                .trim(from: 0, to: CGFloat(clamped))
                .stroke(Color.blue, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
    }
}

struct SurfaceBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            )
    }
}

extension View {
    func heroSurface() -> some View {
        modifier(SurfaceBackground())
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
