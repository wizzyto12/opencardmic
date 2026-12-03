import SwiftUI

struct AddDeviceSheet: View {
    @ObservedObject var controller: SyncController
    @State private var chosenSerial: String?
    @State private var measured: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 20) {
                    content
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 26)
                .padding(.top, 36)
                .padding(.bottom, 24)
                .reportsSheetHeight(bottomInset: proxy.safeAreaInsets.bottom)
            }
        }
        .onPreferenceChange(SheetContentHeight.self) { measured = $0 }
        .presentationDetents([.height(SheetDetentRule.height(measured: measured, fallback: 420)), .large])
        .presentationDragIndicator(.visible)
        .onAppear { adoptFirstCandidate(controller.addPhase) }
        .onChange(of: controller.addPhase) { phase in
            adoptFirstCandidate(phase)
        }
    }

    private func adoptFirstCandidate(_ phase: AddPhase?) {
        guard chosenSerial == nil, let phase = phase else { return }
        if case .candidates(let list) = phase, let first = list.first {
            chosenSerial = first.serial
        }
    }

    @ViewBuilder
    private var content: some View {
        if let phase = controller.addPhase {
            switch phase {
            case .candidates(let list):
                candidateContent(list)
            case .connecting:
                ProgressView()
                Text("Connecting…")
                    .font(.title2.weight(.semibold))
                Button("Cancel") { controller.cancelAddCard() }
                    .buttonStyle(TileSecondaryStyle())
            case .error(let message):
                Image(systemName: "exclamationmark.circle")
                    .font(.largeTitle)
                    .foregroundColor(.red)
                    .accessibilityHidden(true)
                Text("Couldn't connect to device")
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center)
                Text(message)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                Button("Search Again") { controller.startAddCard() }
                    .buttonStyle(TileProminentStyle())
                Button("Cancel") { controller.cancelAddCard() }
                    .buttonStyle(TileSecondaryStyle())
            case .scanning, .noneFound:
                ProgressView()
            }
        } else {
            ProgressView()
        }
    }

    @ViewBuilder
    private func candidateContent(_ list: [Candidate]) -> some View {
        if let candidate = resolve(list) {
            DeviceGlyph(width: 102, height: 75)
            Text(candidate.name)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
            Text("SN \(candidate.serial)")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .textSelection(.enabled)
                .multilineTextAlignment(.center)
            if list.count > 1 {
                chooser(list, selected: candidate)
            }
            Button("Connect") { controller.confirmCandidate(candidate) }
                .buttonStyle(TileProminentStyle())
            Button("Not Now") { controller.cancelAddCard() }
                .buttonStyle(TileSecondaryStyle())
        } else {
            ProgressView()
        }
    }

    private func resolve(_ list: [Candidate]) -> Candidate? {
        if let serial = chosenSerial, let match = list.first(where: { $0.serial == serial }) {
            return match
        }
        return list.first
    }

    private func chooser(_ list: [Candidate], selected: Candidate) -> some View {
        Menu {
            ForEach(list) { item in
                Button {
                    chosenSerial = item.serial
                } label: {
                    if item.serial == selected.serial {
                        Label("\(item.name) · SN \(item.serial)", systemImage: "checkmark")
                    } else {
                        Text("\(item.name) · SN \(item.serial)")
                    }
                }
            }
        } label: {
            Label("Choose Another Device", systemImage: "chevron.up.chevron.down")
                .font(.subheadline)
                .frame(minHeight: 44)
        }
    }
}
