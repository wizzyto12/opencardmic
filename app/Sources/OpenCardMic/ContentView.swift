import SwiftUI

struct ContentView: View {
    @ObservedObject var controller: SyncController
    @Environment(\.scenePhase) private var scenePhase
    @State private var showScanner = false
    @State private var manualURL = ""
    @State private var manualToken = ""
    @State private var manualName = ""

    var body: some View {
        List {
            homeSection
            addSection
            cardsSection
            serverSection
            transferSection
            recordingsSection
            logSection
        }
        .sheet(isPresented: $showScanner) {
            scannerSheet
        }
        .onChange(of: scenePhase) { phase in
            controller.setForeground(phase == .active)
        }
        .onAppear {
            if controller.autoSync { controller.syncNow() }
        }
    }

    // MARK: sections

    private var homeSection: some View {
        Section(header: Text("Състояние")) {
            Text(describe(controller.homeState))
            Text(controller.status).font(.caption)
            if let meta = controller.selectedMeta {
                Text("Батерия при последна връзка: \(meta.battery.map { String($0) } ?? "?")% · фърмуер \(meta.firmware ?? "?")")
                    .font(.caption)
            }
            Text(lastSyncLine).font(.caption)
            HStack {
                Button("Синхронизирай") { controller.syncNow() }
                    .disabled(controller.running || controller.selectedCard == nil)
                Spacer()
                Toggle("Авто", isOn: $controller.autoSync).labelsHidden()
            }
            if controller.bluetooth == .off || controller.bluetooth == .denied {
                Button("Отвори Настройки") { controller.openAppSettings() }
            }
            if controller.pendingUploadCount > 0 {
                Button("Чакат за качване: \(controller.pendingUploadCount) — опитай пак") {
                    controller.retryUploads()
                }
                .disabled(controller.running)
            }
        }
    }

    @ViewBuilder
    private var addSection: some View {
        if let phase = controller.addPhase {
            Section(header: Text("Добавяне на карта")) {
                switch phase {
                case .scanning:
                    Text("Търся карта…")
                    Button("Отказ") { controller.cancelAddCard() }
                case .candidates(let list):
                    ForEach(list) { c in
                        VStack(alignment: .leading) {
                            Text(c.name)
                            Text("\(c.serial) · \(c.rssi) dBm").font(.caption)
                            Button("Свържи") { controller.confirmCandidate(c) }
                        }
                    }
                    Button("Не сега") { controller.cancelAddCard() }
                case .connecting:
                    Text("Свързвам се…")
                    Button("Отказ") { controller.cancelAddCard() }
                case .noneFound:
                    Text("Няма открита карта")
                    Button("Търси отново") { controller.startAddCard() }
                    Button("Затвори") { controller.cancelAddCard() }
                case .error(let message):
                    Text(message)
                    Button("Търси отново") { controller.startAddCard() }
                    Button("Затвори") { controller.cancelAddCard() }
                }
            }
        }
    }

    private var cardsSection: some View {
        Section(header: Text("Карти")) {
            ForEach(controller.pairedCards) { card in
                HStack {
                    VStack(alignment: .leading) {
                        Text(card.name)
                        Text(card.serial).font(.caption)
                    }
                    Spacer()
                    if card.serial == controller.selectedSerial {
                        Text("избрана").font(.caption)
                    } else {
                        Button("Избери") { controller.selectCard(card.serial) }
                            .buttonStyle(.borderless)
                    }
                    Button("Забрави") { controller.forgetCard(card.serial) }
                        .buttonStyle(.borderless)
                        .disabled(!controller.canForget(card.serial))
                }
            }
            Button("Добави карта") { controller.startAddCard() }
                .disabled(controller.running || controller.addPhase != nil)
        }
    }

    private var serverSection: some View {
        Section(header: Text("Сървър")) {
            Text(describe(controller.serverStatus))
            if let cfg = controller.serverConfig {
                Text("\(cfg.name) · \(cfg.url)").font(.caption)
            }
            if let error = controller.setupError {
                Text(error).font(.caption).foregroundColor(.red)
            }
            Button("Сканирай QR") {
                controller.setCameraAccess(CameraAccess.current)
                showScanner = true
            }
            Button("Провери сървъра") { controller.recheckServer() }
            TextField("http://адрес:порт", text: $manualURL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
            TextField("Ключ", text: $manualToken)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
            TextField("Име", text: $manualName)
            Button("Запази ръчно") {
                controller.saveManualServer(url: manualURL, token: manualToken, name: manualName)
            }
            if controller.serverConfig != nil {
                Button("Изтрий сървъра") { controller.clearServer() }
            }
        }
    }

    @ViewBuilder
    private var transferSection: some View {
        if let t = controller.transfer {
            Section(header: Text("Прехвърляне")) {
                Text("\(t.fileName) (\(t.fileIndex)/\(t.fileCount))")
                ProgressView(value: t.fraction)
                Text(transferLine(t))
                    .font(.caption)
                    .monospacedDigit()
            }
        }
    }

    private var recordingsSection: some View {
        Section(header: Text("Записи")) {
            if controller.rows.isEmpty {
                Text("Няма данни").foregroundColor(.secondary)
            }
            ForEach(controller.rows) { row in
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.date.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? row.name)
                    Text("\(CardProtocol.formatDuration(row.durationS)) · \(formatSize(row.size)) · \(row.state.label)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private var logSection: some View {
        Section(header: Text("Лог")) {
            Button("Копирай лога") { controller.copyLog() }
            ForEach(controller.logLines.indices, id: \.self) { i in
                Text(controller.logLines[i])
                    .font(.system(size: 10, design: .monospaced))
            }
        }
    }

    private var scannerSheet: some View {
        ZStack(alignment: .topTrailing) {
            if controller.cameraAccess == .denied || controller.cameraAccess == .unavailable {
                VStack(spacing: 12) {
                    Text(controller.cameraAccess == .denied ? "Няма достъп до камерата" : "Камерата не е налична")
                    if controller.cameraAccess == .denied {
                        Button("Отвори Настройки") { controller.openAppSettings() }
                    }
                }
            } else {
                QRScannerView(onCode: { code in
                    if controller.applySetup(code) {
                        showScanner = false
                    }
                }, onAccess: { access in
                    controller.setCameraAccess(access)
                })
                .ignoresSafeArea()
            }
            Button("Затвори") { showScanner = false }
                .padding()
        }
    }

    // MARK: helpers

    private var lastSyncLine: String {
        guard let date = controller.lastSync else { return "Последна синхронизация: —" }
        let when = date.formatted(date: .abbreviated, time: .shortened)
        return "Последна синхронизация: \(when) — \(controller.lastSyncOK ? "успешна" : "с проблеми")"
    }

    private func describe(_ state: HomeState) -> String {
        switch state {
        case .noCard: return "Няма добавена карта"
        case .adding: return "Добавяне на карта"
        case .bluetoothOff: return "Bluetooth е изключен"
        case .bluetoothDenied: return controller.bluetoothRestricted ? "Bluetooth е ограничен" : "Няма достъп до Bluetooth"
        case .bluetoothUnsupported: return "Bluetooth не се поддържа"
        case .preparing: return "Подготвям Bluetooth…"
        case .cardMissing(let name): return "\(name) не е наблизо"
        case .idle: return "Готово"
        case .syncing: return "Синхронизира се"
        }
    }

    private func describe(_ status: ServerStatus) -> String {
        switch status {
        case .notConfigured: return "Няма сървър"
        case .checking: return "Проверявам сървъра…"
        case .ok(let name): return "Свързан: \(name)"
        case .unreachable: return "Сървърът не е достъпен"
        case .unauthorized: return "Грешен ключ"
        }
    }

    private func transferLine(_ t: TransferProgress) -> String {
        let done = formatSize(t.receivedBytes)
        let total = formatSize(t.totalBytes)
        let percent = Int(t.fraction * 100)
        let speed = formatSize(Int(t.bytesPerSecond))
        var eta = "—"
        if let e = t.etaSeconds {
            eta = "\(Int(e)) s"
        }
        return "\(done) / \(total) · \(percent)% · \(speed)/s · \(eta)"
    }

    private func formatSize(_ bytes: Int) -> String {
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
