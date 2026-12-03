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

    var body: some View {
        content
            .tint(BoardColor.link)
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

    /// Installed version line: shown only while the number can still be trusted (see `UpdateCopy`).
    private var versionLine: String? {
        guard UpdateCopy.showsInstalledVersion(stage), let v = controller.firmwareVersion else { return nil }
        return "\(Copy.Update.installedVersion) \(v)"
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .pairing:
            pairing
        case .ready:
            TimelineView(.periodic(from: Date(), by: 3)) { _ in
                stageView(progress: nil)
            }
        case .running(let progress):
            stageView(progress: progress)
        default:
            stageView(progress: nil)
        }
    }

    /// Every stage but the pairing one: device row, heading, optional progress and note, one action.
    private func stageView(progress: FirmwareProgress?) -> some View {
        let release = controller.firmwareStatus.release
        let slot = release.map { controller.firmwareSlot($0) }
        let stage = self.stage
        let heading = UpdateCopy.heading(stage, required: controller.firmwareStatus.isRequired)
        var caption = heading.caption
        if stage == .blocked || stage == .checking, let text = slot?.text { caption = text }
        if case .failed(let reason) = model.state { caption = FirmwareFailureCaption.make(reason: reason) }
        if case .done(let version) = model.state { caption = "Version \(version). \(Copy.Update.readyToSync)" }
        return UpdateFrame(leading: UpdateCopy.offersLater(stage) ? Copy.Update.later : nil, onLeading: close, content: {
            UpdateDeviceRow(name: name, color: controller.selectedColor, versionLine: versionLine)
            if stage == .done { UpdateDoneMark() }
            UpdateHeading(title: heading.title, caption: caption)
                .accessibilityElement(children: .combine)
            if let progress = progress, progress.phase != .restarting {
                let measured = !(progress.phase == .installing && !progress.cancelable)
                UpdateProgressBlock(label: progress.phase == .installing ? Copy.Update.installing : Copy.Update.downloading,
                                    fraction: measured ? progress.fraction : nil)
            }
            if stage == .installing { UpdateCallout(text: Copy.Update.keepAppOpen) }
        }, actions: {
            actions(stage: stage, progress: progress, slot: slot)
        })
    }

    @ViewBuilder
    private func actions(stage: FirmwareUpdateStage, progress: FirmwareProgress?, slot: FirmwareSlot?) -> some View {
        switch stage {
        case .ready, .blocked:
            Button(Copy.Update.install) { controller.startFirmwareUpdate() }
                .buttonStyle(SheetPrimaryStyle())
                .disabled(!(slot?.installEnabled ?? false) || controller.firmwareBusy)
        case .checking:
            Button(Copy.Update.install) {}
                .buttonStyle(SheetPrimaryStyle())
                .disabled(true)
        case .downloading, .installing:
            if let progress = progress, progress.cancelable {
                Button(Copy.Pairing.cancel) { controller.cancelFirmwareUpdate() }
                    .buttonStyle(SheetPrimaryStyle())
            } else {
                Button(Copy.Update.installingButton) {}
                    .buttonStyle(SheetPrimaryStyle())
                    .disabled(true)
            }
        case .restarting:
            Button(Copy.Update.restartingButton) {}
                .buttonStyle(SheetPrimaryStyle())
                .disabled(true)
        case .verifying:
            Button(Copy.Update.checkingButton) {}
                .buttonStyle(SheetPrimaryStyle())
                .disabled(true)
        case .done:
            Button(Copy.Pairing.done, action: close)
                .buttonStyle(SheetPrimaryStyle())
        case .failed:
            Button(Copy.Update.tryAgain) { controller.startFirmwareUpdate() }
                .buttonStyle(SheetPrimaryStyle())
        case .upToDate:
            Button(Copy.Pairing.done, action: close)
                .buttonStyle(SheetSecondaryStyle(fill: true))
        case .pairAgain:
            EmptyView()
        }
    }

    // MARK: pairing continuation

    /// The update's pair-again step is the setup sheet's device view: same art, marks, copy and result, inside this surface.
    @ViewBuilder
    private var pairing: some View {
        if let model = SetupDeviceCopy.model(stage: .pairing, pairing: controller.pairingPhase, deviceName: name) {
            UpdateFrame(leading: model.canCancel ? Copy.Setup.cancel : nil, onLeading: {
                controller.cancelPairing()
                close()
            }, content: {
                // The compact device row stays; only the instruction, marks and status are shared with the setup sheet.
                UpdateDeviceRow(name: name, color: controller.selectedColor, versionLine: versionLine)
                SetupDeviceView(model: model, color: controller.selectedColor, showsIdentity: false)
            }, actions: {
                if let action = model.action {
                    SetupPrimaryButton(title: action.title) {
                        switch action {
                        case .done: close()
                        default: controller.pairDevice(context: .firmwareInstalled, source: .retry)
                        }
                    }
                }
            })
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
