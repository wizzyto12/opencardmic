import SwiftUI
import UIKit

/// The device update as one bottom sheet, from "Install" to the verified result. The content changes inside the sheet;
/// nothing is stacked and Home is never visited between phases (so `firmwareScreenClosed` fires once, on dismissal).
struct FirmwareUpdateSheet: View {
    @ObservedObject var controller: SyncController
    @ObservedObject var model: FirmwareUpdateModel
    var close: () -> Void

    init(controller: SyncController, close: @escaping () -> Void) {
        self.controller = controller
        self.model = controller.firmwareModel
        self.close = close
    }

    private var name: String { return controller.selectedCard?.name ?? "Device" }

    private var isRunning: Bool {
        if case .running = model.state { return true }
        return false
    }

    private var versionText: String? {
        guard let release = controller.firmwareStatus.release else { return nil }
        guard let current = controller.firmwareVersion else { return "v\(release.version)" }
        return "v\(current) → v\(release.version)"
    }

    var body: some View {
        content
            .sheetStyle(height: 560, dismissable: !isRunning)
            .onAppear { controller.firmwareScreenOpened() }
            .onDisappear { controller.firmwareScreenClosed() }
            .task {
                while !Task.isCancelled {
                    await controller.refreshFirmwareSnapshot(maxAge: 4)
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
            .onChange(of: model.state) { state in
                if case .done(let version) = state { finish(version) }
            }
            .onChange(of: controller.accessLimited) { limited in
                // The device got locked: only the in-flight pairing continuation may stay.
                if limited, model.state != .pairing, !isRunning { close() }
            }
    }

    /// Success is shown long enough to be read or announced, then the sheet closes by itself.
    private func finish(_ version: String) {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        UIAccessibility.post(notification: .announcement, argument: "Updated to v\(version)")
        let delay: UInt64 = UIAccessibility.isVoiceOverRunning ? 3_000_000_000 : 1_500_000_000
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: delay)
            if case .done = model.state { close() }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .ready:
            ready
        case .running(let progress):
            running(progress)
        case .done(let version):
            SheetFrame(closeLabel: nil, onClose: close) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 44))
                    .foregroundColor(.green)
                    .accessibilityHidden(true)
                SheetDeviceArt(small: true)
                SheetTitle(text: "Updated to v\(version)")
            }
        case .failed(let reason):
            SheetFrame(closeLabel: "Close", onClose: close, content: {
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: 44))
                    .foregroundColor(.secondary)
                    .accessibilityHidden(true)
                SheetDeviceArt(small: true)
                SheetTitle(text: "Update didn't finish")
                SheetCaption(text: "Your device is still on v\(controller.firmwareVersion?.description ?? "its previous version").")
                if !reason.isEmpty { SheetCaption(text: reason) }
            }, actions: {
                Button("Try again") { controller.startFirmwareUpdate() }
                    .buttonStyle(TileProminentStyle())
                    .frame(minHeight: 50)
                    .disabled(controller.firmwareStatus.release == nil)
            })
        case .pairing:
            pairing
        case .verifying:
            SheetFrame(closeLabel: "Close", onClose: close) {
                Text(name).font(.footnote).foregroundColor(.secondary)
                SheetDeviceArt(small: true)
                SheetTitle(text: "Checking the update")
                SheetCaption(text: "Keep the device nearby.")
                ProgressView().padding(.top, 8)
            }
        }
    }

    // MARK: ready

    @ViewBuilder
    private var ready: some View {
        if let release = controller.firmwareStatus.release {
            TimelineView(.periodic(from: Date(), by: 3)) { _ in
                let slot = controller.firmwareSlot(release)
                SheetFrame(closeLabel: "Close", onClose: close, content: {
                    Text(name).font(.footnote).foregroundColor(.secondary)
                    SheetDeviceArt()
                    SheetTitle(text: controller.firmwareStatus.isRequired ? "Update required" : "Update available")
                    if let versionText = versionText {
                        Text(versionText)
                            .font(.footnote.monospacedDigit())
                            .foregroundColor(.secondary)
                            .accessibilityLabel("Update from \(controller.firmwareVersion?.description ?? "current") to \(release.version.description)")
                    }
                    Text(slot.text ?? " ")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(minHeight: 22)
                        .fixedSize(horizontal: false, vertical: true)
                }, actions: {
                    Button("Install") { controller.startFirmwareUpdate() }
                        .buttonStyle(TileProminentStyle())
                        .frame(minHeight: 50)
                        .disabled(!slot.installEnabled || controller.firmwareBusy)
                    Button("Later", action: close)
                        .buttonStyle(TileSecondaryStyle())
                })
            }
        } else {
            SheetFrame(closeLabel: "Close", onClose: close, content: {
                SheetDeviceArt()
                SheetTitle(text: "Up to date")
            }, actions: {
                Button("Done", action: close)
                    .buttonStyle(TileSecondaryStyle())
            })
        }
    }

    // MARK: running

    private func running(_ progress: FirmwareProgress) -> some View {
        let measured = !(progress.phase == .installing && !progress.cancelable)
        return SheetFrame(closeLabel: nil, onClose: close, content: {
            Text(name).font(.footnote).foregroundColor(.secondary)
            SheetDeviceArt(small: true)
            switch progress.phase {
            case .restarting:
                SheetTitle(text: "Restarting the device")
                ProgressView().padding(.top, 8)
            case .downloading:
                SheetTitle(text: "Downloading")
                bar(progress, label: "Downloading", measured: true)
            case .installing:
                SheetTitle(text: "Installing")
                Text("About 1 minute").font(.footnote).foregroundColor(.secondary)
                bar(progress, label: "Installing", measured: measured)
                Text("Keep your phone near the device")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
        }, actions: {
            // The slot keeps its height when Cancel goes away, so nothing above it moves.
            if progress.phase != .restarting {
                if progress.cancelable {
                    Button("Cancel") { controller.cancelFirmwareUpdate() }
                        .buttonStyle(TileSecondaryStyle())
                } else {
                    Color.clear.frame(height: 44)
                }
            }
        })
    }

    @ViewBuilder
    private func bar(_ progress: FirmwareProgress, label: String, measured: Bool) -> some View {
        VStack(spacing: 8) {
            if measured {
                ProgressView(value: min(1, max(0, progress.fraction.isFinite ? progress.fraction : 0)))
                    .tint(.blue)
                    .accessibilityLabel(label)
                    .accessibilityValue("\(progress.percent) percent")
                Text("\(progress.percent)%")
                    .font(.footnote.monospacedDigit())
                    .foregroundColor(.secondary)
                    .accessibilityHidden(true)
            } else {
                // Verification has no measured progress: a full bar would read as "done".
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(.blue)
                    .accessibilityLabel(label)
            }
        }
        .padding(.top, 4)
    }

    // MARK: pairing continuation

    @ViewBuilder
    private var pairing: some View {
        switch controller.pairingPhase {
        case .timedOut, .refused:
            let refused = controller.pairingPhase == .refused
            SheetFrame(closeLabel: "Close", onClose: close, content: {
                Text(name).font(.footnote).foregroundColor(.secondary)
                SheetDeviceArt(small: true)
                SheetTitle(text: refused ? "Pairing declined" : "Pairing timed out")
                SheetCaption(text: refused ? "The device didn't accept pairing." : "Keep the device nearby and try again.")
            }, actions: {
                Button("Try Again") { controller.pairDevice(context: .firmwareInstalled) }
                    .buttonStyle(TileProminentStyle())
                    .frame(minHeight: 50)
            })
        default:
            PairingProgressStep(deviceName: name, phase: controller.pairingPhase, installed: true, closeLabel: "Close",
                                onCancel: {
                                    controller.cancelPairing()
                                    close()
                                })
        }
    }
}
