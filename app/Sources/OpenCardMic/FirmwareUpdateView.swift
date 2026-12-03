import SwiftUI
import UIKit

/// The device update as one bottom sheet, from "Install" to the verified result. The content changes inside the sheet;
/// nothing is stacked and Home is never visited between phases (so `firmwareScreenClosed` fires once, on dismissal).
struct FirmwareUpdateSheet: View {
    @ObservedObject var controller: SyncController
    @ObservedObject var model: FirmwareUpdateModel
    var close: () -> Void
    @Environment(\.sheetHost) private var host

    init(controller: SyncController, close: @escaping () -> Void) {
        self.controller = controller
        self.model = controller.firmwareModel
        self.close = close
    }

    private var name: String { return controller.selectedCard?.name ?? "Device" }

    /// The one state machine of the surface; `isRunning` is its lock (device being written or restarted).
    private var stage: FirmwareUpdateStage {
        let release = controller.firmwareStatus.release
        return FirmwareUpdateStage.resolve(state: model.state, hasRelease: release != nil,
                                           checking: controller.firmwareChecking,
                                           slot: release.map { controller.firmwareSlot($0) })
    }

    private var isRunning: Bool { return stage.isLocked }

    private var versionText: String? {
        guard let release = controller.firmwareStatus.release else { return nil }
        guard let current = controller.firmwareVersion else { return "v\(release.version)" }
        return "v\(current) → v\(release.version)"
    }

    var body: some View {
        content
            .modifier(SheetOnlyStyle(active: host == .sheet, dismissable: !isRunning))
            .modifier(PushedFirmwareChrome(active: host == .pushed, locked: isRunning))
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

    /// The verified result stays until the user taps Done; nothing closes by itself.
    private func finish(_ version: String) {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        UIAccessibility.post(notification: .announcement, argument: "Updated to v\(version)")
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .ready:
            ready
        case .running(let progress):
            running(progress)
        case .done(let version):
            ResultStep(kind: .success, deviceName: nil, title: Copy.Update.updated(version), caption: nil, closeLabel: nil,
                       primaryTitle: Copy.Pairing.done, primary: close)
        case .failed(let reason):
            ResultStep(kind: .failure, deviceName: nil, title: Copy.Update.failedTitle,
                       caption: FirmwareFailureCaption.make(reason: reason),
                       closeLabel: "Close", onClose: close, primaryTitle: "Try again",
                       primary: { controller.startFirmwareUpdate() })
        case .pairing:
            pairing
        case .verifying:
            ResultStep(kind: .neutral, deviceName: name, title: Copy.Update.checking, caption: Copy.Update.keepNearby,
                       closeLabel: "Close", onClose: close)
        }
    }

    // MARK: ready

    @ViewBuilder
    private var ready: some View {
        if let release = controller.firmwareStatus.release {
            TimelineView(.periodic(from: Date(), by: 3)) { _ in
                let slot = controller.firmwareSlot(release)
                SheetFrame(closeLabel: "Close", onClose: close, content: {
                    VStack(spacing: 6) {
                        SheetTitle(text: controller.firmwareStatus.isRequired ? Copy.Update.required : Copy.Update.available)
                        Text(name).font(.subheadline).foregroundColor(.secondary)
                        if let versionText = versionText {
                            Text(versionText)
                                .font(.subheadline.monospacedDigit())
                                .foregroundColor(.secondary)
                                .accessibilityLabel("Update from \(controller.firmwareVersion?.description ?? "current") to \(release.version.description)")
                        }
                        if let reason = slot.text {
                            Text(reason)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 4)
                        }
                    }
                }, actions: {
                    PrimaryActionButton(title: Copy.Update.install) { controller.startFirmwareUpdate() }
                        .disabled(!slot.installEnabled || controller.firmwareBusy)
                    SecondaryActionButton(title: Copy.Update.later, action: close)
                })
            }
        } else {
            SheetFrame(closeLabel: "Close", onClose: close, content: {
                SheetTitle(text: Copy.Update.upToDate)
            }, actions: {
                SecondaryActionButton(title: Copy.Pairing.done, action: close)
            })
        }
    }

    // MARK: running

    private func running(_ progress: FirmwareProgress) -> some View {
        let measured = !(progress.phase == .installing && !progress.cancelable)
        return SheetFrame(closeLabel: nil, onClose: close, content: {
            Text(name).font(.subheadline).foregroundColor(.secondary)
            switch progress.phase {
            case .restarting:
                SheetTitle(text: "Restarting the device")
                ProgressView().padding(.top, 8)
            case .downloading:
                SheetTitle(text: "Downloading")
                bar(progress, label: "Downloading", measured: true)
            case .installing:
                SheetTitle(text: "Installing")
                bar(progress, label: "Installing", measured: measured, estimate: Copy.Update.installEstimate)
                VStack(spacing: 4) {
                    Text(Copy.Update.keepOpenAndNear)
                    Text(Copy.Update.screenStaysAwake)
                }
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            }
        }, actions: {
            if progress.phase != .restarting, progress.cancelable {
                SecondaryActionButton(title: Copy.Pairing.cancel) { controller.cancelFirmwareUpdate() }
            }
        })
    }

    @ViewBuilder
    private func bar(_ progress: FirmwareProgress, label: String, measured: Bool, estimate: String? = nil) -> some View {
        VStack(spacing: 8) {
            if measured {
                ProgressView(value: min(1, max(0, progress.fraction.isFinite ? progress.fraction : 0)))
                    .accessibilityLabel(label)
                    .accessibilityValue("\(progress.percent) percent")
                HStack {
                    if let estimate = estimate { Text(estimate) }
                    Spacer(minLength: 8)
                    Text("\(progress.percent)%").monospacedDigit()
                }
                .font(.footnote)
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
            } else {
                // Verification has no measured progress: a full bar would read as "done".
                ProgressView()
                    .progressViewStyle(.linear)
                    .accessibilityLabel(label)
            }
        }
        .padding(.top, 4)
    }

    // MARK: pairing continuation

    @ViewBuilder
    private var pairing: some View {
        switch controller.pairingPhase {
        case .timedOut:
            ResultStep(kind: .neutral, deviceName: name, title: Copy.Pairing.timedOutTitle, caption: Copy.Pairing.timedOutCaption,
                       closeLabel: "Close", onClose: close, primaryTitle: Copy.Pairing.tryAgain,
                       primary: { controller.pairDevice(context: .firmwareInstalled) })
        case .refused:
            ResultStep(kind: .neutral, deviceName: name, title: Copy.Pairing.refusedTitle, caption: Copy.Pairing.refusedCaption,
                       closeLabel: "Close", onClose: close, primaryTitle: Copy.Pairing.tryAgain,
                       primary: { controller.pairDevice(context: .firmwareInstalled) })
        default:
            PairingStage(deviceName: name, phase: controller.pairingPhase, installed: true, color: controller.selectedColor, closeLabel: "Close",
                         onCancel: {
                             controller.cancelPairing()
                             close()
                         }, onDone: close)
        }
    }
}

/// Pushed into Settings, the update has the navigation bar's title, and while it can't be cancelled the back button and the
/// swipe-back gesture are off.
struct PushedFirmwareChrome: ViewModifier {
    var active: Bool
    var locked: Bool

    func body(content: Content) -> some View {
        if active {
            content
                .navigationTitle(Copy.DeviceInfo.firmwareHeader)
                .navigationBarTitleDisplayMode(.inline)
                .navigationBarBackButtonHidden(locked)
                .background(PopGestureLock(locked: locked))
        } else {
            content
        }
    }
}

/// Turns the interactive pop gesture of the hosting navigation controller off while `locked`.
struct PopGestureLock: UIViewControllerRepresentable {
    var locked: Bool

    func makeUIViewController(context: Context) -> Holder { Holder() }

    func updateUIViewController(_ controller: Holder, context: Context) {
        controller.locked = locked
        controller.apply()
    }

    final class Holder: UIViewController {
        var locked = false
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            apply()
        }
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            navigationController?.interactivePopGestureRecognizer?.isEnabled = true
        }
        func apply() {
            navigationController?.interactivePopGestureRecognizer?.isEnabled = !locked
        }
    }
}

/// The sheet's detent and dismissal policy, only when the update really is a sheet; pushed into Settings the navigation
/// stack owns those and must not inherit them.
struct SheetOnlyStyle: ViewModifier {
    var active: Bool
    var dismissable: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if active {
            content.sheetStyle(dismissable: dismissable)
        } else {
            content
        }
    }
}
