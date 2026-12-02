import SwiftUI

struct FirmwareUpdateView: View {
    @ObservedObject var controller: SyncController
    @ObservedObject var model: FirmwareUpdateModel
    @Environment(\.dismiss) private var dismiss

    init(controller: SyncController) {
        self.controller = controller
        self.model = controller.firmwareModel
    }

    private var isRunning: Bool {
        if case .running = model.state { return true }
        return false
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                card
                if isRunning {
                    Text("Keep the app open and the phone near the device")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Device Update")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isRunning)
        .onAppear { controller.firmwareScreenOpened() }
        .onDisappear { controller.firmwareScreenClosed() }
        .task {
            while !Task.isCancelled {
                await controller.refreshFirmwareSnapshot(maxAge: 4)
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    @ViewBuilder
    private var card: some View {
        switch model.state {
        case .ready:
            readyCard
        case .running(let progress):
            runningCard(progress)
        case .done(let version):
            resultCard(symbol: "checkmark.circle", tint: .secondary, text: "Updated to \(version)") {
                Button("Done") {
                    model.state = .ready
                    dismiss()
                }
                .buttonStyle(TileProminentStyle())
            }
        case .failed(let reason):
            resultCard(symbol: "exclamationmark.circle", tint: .red, text: reason) {
                Button("Try again") { controller.startFirmwareUpdate() }
                    .buttonStyle(TileProminentStyle())
            }
        }
    }

    private func versionLine(_ release: FirmwareRelease, compact: Bool) -> some View {
        HStack(spacing: 14) {
            Text(controller.firmwareVersion?.description ?? "")
                .font(compact ? .subheadline : .title3)
                .foregroundColor(.secondary)
            Image(systemName: "arrow.right")
                .font(compact ? .caption : .body)
                .foregroundColor(.secondary)
            Text(release.version.description)
                .font((compact ? Font.subheadline : Font.title3).weight(.semibold))
        }
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Update from \(controller.firmwareVersion?.description ?? "current") to \(release.version.description)")
    }

    @ViewBuilder
    private var readyCard: some View {
        if let release = controller.firmwareStatus.release {
            TimelineView(.periodic(from: Date(), by: 3)) { _ in
                let blockers = controller.firmwareBlockers(release)
                VStack(spacing: 18) {
                    if blockers.isEmpty && model.readError == nil {
                        DeviceGlyph()
                    }
                    versionLine(release, compact: !blockers.isEmpty || model.readError != nil)
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(blockers, id: \.self) { blocker in
                            warningRow(blocker.text)
                        }
                        if let error = model.readError {
                            warningRow(error)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Update") { controller.startFirmwareUpdate() }
                        .buttonStyle(TileProminentStyle())
                        .disabled(!blockers.isEmpty || model.snapshot == nil || model.readError != nil || controller.firmwareBusy)
                }
                .padding(22)
                .frame(maxWidth: .infinity)
                .heroSurface()
            }
        } else {
            VStack(spacing: 18) {
                DeviceGlyph()
                Text("Up to date")
                    .font(.title3.weight(.semibold))
            }
            .padding(22)
            .frame(maxWidth: .infinity)
            .heroSurface()
        }
    }

    private func warningRow(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundColor(.orange)
                .accessibilityHidden(true)
            Text(text).font(.subheadline)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private func runningCard(_ progress: FirmwareProgress) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 13) {
                DeviceGlyph()
                Text(controller.selectedCard?.name ?? "")
                    .font(.headline)
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(progress.phase.label)
                        .font(.title3.weight(.semibold))
                    Spacer(minLength: 8)
                    Text("\(progress.percent)%")
                        .font(.title3.weight(.semibold))
                        .monospacedDigit()
                        .foregroundColor(.blue)
                }
                .accessibilityHidden(true)
                ProgressView(value: min(1, max(0, progress.fraction.isFinite ? progress.fraction : 0)))
                    .tint(.blue)
                    .accessibilityLabel(progress.phase.label)
                    .accessibilityValue("\(progress.percent) percent")
            }
            if progress.cancelable {
                Button("Cancel") { controller.cancelFirmwareUpdate() }
                    .buttonStyle(TileSecondaryStyle())
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .heroSurface()
        .animation(.easeOut(duration: 0.2), value: progress.cancelable)
    }

    private func resultCard<Action: View>(symbol: String,
                                          tint: Color,
                                          text: String,
                                          @ViewBuilder action: () -> Action) -> some View {
        VStack(spacing: 18) {
            Image(systemName: symbol)
                .font(.largeTitle)
                .foregroundColor(tint)
                .accessibilityHidden(true)
            Text(text)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
            action()
        }
        .padding(22)
        .frame(maxWidth: .infinity)
        .heroSurface()
    }
}
