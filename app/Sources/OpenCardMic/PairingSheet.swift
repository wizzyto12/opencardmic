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
            .sheetStyle()
            .onChange(of: controller.pairingPhase) { phase in
                announce(phase)
            }
    }

    @ViewBuilder
    private var content: some View {
        switch controller.pairingPhase {
        case .intro, .waiting, .authenticating, .success:
            // One view for the whole attempt; "Pair" on Home already was the consent, so the attempt starts here.
            PairingStage(deviceName: name, phase: controller.pairingPhase, installed: installed, color: controller.selectedColor,
                         closeLabel: Copy.Pairing.close, onCancel: { controller.pairingSheetDismissed() },
                         onDone: { controller.pairingSheetDismissed() })
                .onAppear {
                    if controller.pairingPhase == .intro { controller.pairDevice() }
                }
        case .timedOut:
            ResultStep(kind: .neutral, deviceName: name, title: Copy.Pairing.timedOutTitle, caption: Copy.Pairing.timedOutCaption,
                       closeLabel: Copy.Pairing.close, onClose: { controller.pairingSheetDismissed() },
                       primaryTitle: Copy.Pairing.tryAgain, primary: { controller.pairDevice() })
        case .refused:
            ResultStep(kind: .neutral, deviceName: name, title: Copy.Pairing.refusedTitle, caption: Copy.Pairing.refusedCaption,
                       closeLabel: Copy.Pairing.close, onClose: { controller.pairingSheetDismissed() },
                       primaryTitle: Copy.Pairing.tryAgain, primary: { controller.pairDevice() })
        }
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
