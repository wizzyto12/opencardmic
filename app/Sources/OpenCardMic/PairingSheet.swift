import SwiftUI
import UIKit

/// Bottom sheet that pairs the selected device. Content follows `controller.pairingPhase`, which is driven by what the
/// device reports; closing it while an attempt runs cancels the attempt.
struct PairingSheet: View {
    @ObservedObject var controller: SyncController

    private var name: String { return controller.selectedCard?.name ?? "Device" }
    private var installed: Bool { return controller.pairingContext == .firmwareInstalled }

    var body: some View {
        content
            .sheetStyle(height: 508)
            .onChange(of: controller.pairingPhase) { phase in
                announce(phase)
            }
    }

    @ViewBuilder
    private var content: some View {
        switch controller.pairingPhase {
        case .intro:
            frame {
                SheetDeviceArt()
                SheetTitle(text: name)
                SheetCaption(text: "Pair this device with your iPhone.")
            } actions: {
                Button("Pair") { controller.pairDevice() }
                    .buttonStyle(TileProminentStyle())
                    .frame(minHeight: 50)
            }
        case .waiting, .authenticating:
            PairingProgressStep(deviceName: name, phase: controller.pairingPhase, installed: installed, closeLabel: "Close pairing",
                                onCancel: { controller.pairingSheetDismissed() })
        case .success:
            frame {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 44))
                    .foregroundColor(.green)
                    .accessibilityHidden(true)
                SheetDeviceArt(small: true)
                SheetTitle(text: "Device paired")
                SheetCaption(text: "\(name) is ready to sync.")
            } actions: {
                Button("Done") { controller.pairingSheetDismissed() }
                    .buttonStyle(TileProminentStyle())
                    .frame(minHeight: 50)
            }
        case .timedOut:
            failure(title: "Pairing timed out", message: "Keep the device nearby and try again.")
        case .refused:
            failure(title: "Pairing declined", message: "The device didn't accept pairing.")
        }
    }

    private func failure(title: String, message: String) -> some View {
        frame {
            Text(name).font(.footnote).foregroundColor(.secondary)
            SheetDeviceArt(small: true)
            SheetTitle(text: title)
            SheetCaption(text: message)
        } actions: {
            Button("Try Again") { controller.pairDevice() }
                .buttonStyle(TileProminentStyle())
                .frame(minHeight: 50)
        }
    }

    private func frame<C: View, A: View>(@ViewBuilder _ content: @escaping () -> C,
                                         @ViewBuilder actions: @escaping () -> A) -> some View {
        SheetFrame(closeLabel: "Close pairing", onClose: { controller.pairingSheetDismissed() },
                   content: { VStack(spacing: 12, content: content) }, actions: actions)
    }

    /// Announces real progress changes once; success also gets haptic feedback once.
    private func announce(_ phase: PairingPhase) {
        switch phase {
        case .waiting(let n?):
            UIAccessibility.post(notification: .announcement, argument: PairingFlow.pressesText(n))
        case .success:
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            UIAccessibility.post(notification: .announcement, argument: "Device paired")
        case .timedOut:
            UIAccessibility.post(notification: .announcement, argument: "Pairing timed out")
        case .refused:
            UIAccessibility.post(notification: .announcement, argument: "Pairing declined")
        default:
            break
        }
    }
}
