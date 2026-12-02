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
            .sheetStyle(height: SheetHeights.height(SheetHeights.pairing(for: controller.pairingPhase)))
            .onChange(of: controller.pairingPhase) { phase in
                announce(phase)
            }
    }

    @ViewBuilder
    private var content: some View {
        switch controller.pairingPhase {
        case .intro:
            SheetFrame(closeLabel: Copy.Pairing.close, onClose: { controller.pairingSheetDismissed() }, content: {
                VStack(spacing: 12) {
                    SheetDeviceArt()
                    SheetTitle(text: name)
                    SheetCaption(text: Copy.Pairing.introCaption)
                }
            }, actions: {
                PrimaryActionButton(title: Copy.Pairing.pair) { controller.pairDevice() }
            })
        case .waiting, .authenticating:
            PairingProgressStep(deviceName: name, phase: controller.pairingPhase, installed: installed,
                                closeLabel: Copy.Pairing.close, onCancel: { controller.pairingSheetDismissed() })
        case .success:
            ResultStep(kind: .success, deviceName: nil, title: Copy.Pairing.successTitle,
                       caption: Copy.Pairing.successCaption(name), closeLabel: Copy.Pairing.close,
                       onClose: { controller.pairingSheetDismissed() },
                       primaryTitle: Copy.Pairing.done, primary: { controller.pairingSheetDismissed() }, showDots: true)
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
