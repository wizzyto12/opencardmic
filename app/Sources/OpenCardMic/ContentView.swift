import SwiftUI

struct ContentView: View {
    @StateObject private var controller = SyncController()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        List {
            Section(header: Text("Сървър")) {
                TextField("http://100.64.0.10:8791", text: $controller.serverURL)
                    .disabled(controller.running)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                Toggle("Автоматично на всеки 3 минути", isOn: $controller.autoSync)
            }

            Section {
                Button(action: { controller.syncNow() }) {
                    Text("Синхронизирай")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(controller.running)
            }

            Section(header: Text("Състояние")) {
                HStack {
                    if controller.running {
                        ProgressView()
                    }
                    Text(controller.status)
                }
                Text("Карта: \(controller.cardText)")
                Text("Последна синхронизация: \(controller.lastSyncText)")
            }

            Section(header: Text("Файлове на картата")) {
                if controller.rows.isEmpty {
                    Text("Няма данни").foregroundColor(.secondary)
                }
                ForEach(controller.rows) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.name).font(.system(.body, design: .monospaced))
                        Text("\(CardProtocol.formatDuration(row.durationS)) · \(formatSize(row.size))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(row.state.text)
                            .font(.caption)
                    }
                }
            }

            Section(header: Text("Лог")) {
                Button("Копирай лога") { controller.copyLog() }
                ForEach(controller.logLines.indices, id: \.self) { i in
                    Text(controller.logLines[i])
                        .font(.system(size: 10, design: .monospaced))
                }
            }
        }
        .onChange(of: scenePhase) { phase in
            controller.setForeground(phase == .active)
        }
        .onAppear {
            if controller.autoSync { controller.syncNow() }
        }
    }

    private func formatSize(_ bytes: Int) -> String {
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
