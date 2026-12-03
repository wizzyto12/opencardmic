import SwiftUI

struct AddDeviceSheet: View {
    @ObservedObject var controller: SyncController
    @State private var chosenSerial: String?

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                ScrollView {
                    VStack(spacing: 16) {
                        content
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 16)
                    .reportsSheetHeight(extra: proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom)
                }
                .bounceOnlyWhenNeeded()
            }
            .navigationTitle("Add Device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(Copy.Pairing.cancel) { controller.cancelAddCard() }
                }
            }
        }
        .sheetStyle()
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
                HStack(spacing: 8) {
                    ProgressView()
                    Text(Copy.Link.connecting).foregroundColor(.secondary)
                }
                .accessibilityElement(children: .combine)
            case .error(let message):
                Image(systemName: "exclamationmark.circle")
                    .font(.largeTitle)
                    .foregroundColor(.secondary)
                    .accessibilityHidden(true)
                SheetTitle(text: "Couldn't connect to device")
                SheetCaption(text: message)
                PrimaryActionButton(title: "Search Again") { controller.startAddCard() }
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
            SheetDeviceArt(color: controller.cardColors.effective(candidate.serial))
            VStack(spacing: 4) {
                SheetTitle(text: candidate.name)
                Text("SN \(candidate.serial)")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.center)
            }
            if list.count > 1 {
                chooser(list, selected: candidate)
            }
            PrimaryActionButton(title: "Connect") { controller.confirmCandidate(candidate) }
            SecondaryActionButton(title: "Not Now") { controller.cancelAddCard() }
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
        Picker("Device", selection: Binding(get: { selected.serial }, set: { chosenSerial = $0 })) {
            ForEach(list) { item in
                Text("\(item.name) · SN \(item.serial)").tag(item.serial)
            }
        }
        .pickerStyle(.menu)
    }
}
