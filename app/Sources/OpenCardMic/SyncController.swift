import Foundation
import SwiftUI
import UIKit

enum RowState: Equatable {
    case unknown
    case onServer
    case needed
    case downloading(Int)
    case pendingUpload
    case uploading
    case uploaded
    case failed(String)

    var text: String {
        switch self {
        case .unknown: return "—"
        case .onServer: return "на сървъра"
        case .needed: return "за сваляне"
        case .downloading(let pct): return "сваля се \(pct)%"
        case .pendingUpload: return "чака качване"
        case .uploading: return "качва се"
        case .uploaded: return "качен"
        case .failed(let msg): return "грешка: \(msg)"
        }
    }
}

struct FileRow: Identifiable {
    let name: String
    let durationS: Int
    let size: Int
    var state: RowState
    var id: String { return name }
}

struct BleOutcome {
    var cardFound = true
    var serverUp = false
    var downloaded = 0
    var failed = 0
}

@MainActor
final class SyncController: ObservableObject {
    static let defaultServer = "http://100.64.0.10:8791"

    @Published var serverURL: String {
        didSet {
            defaults.set(serverURL, forKey: "serverURL")
            if serverURL != oldValue {
                defaults.removeObject(forKey: "uploadedNames")
            }
        }
    }
    @Published var autoSync: Bool {
        didSet {
            defaults.set(autoSync, forKey: "autoSync")
            updateTimer()
        }
    }
    @Published private(set) var running = false
    @Published private(set) var status = "Готово"
    @Published private(set) var cardText = "—"
    @Published private(set) var lastSyncText = "—"
    @Published private(set) var rows: [FileRow] = []
    @Published private(set) var logLines: [String] = []

    private let defaults = UserDefaults.standard
    private var timer: Timer?
    private var foreground = true

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let dateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "dd.MM HH:mm"
        return f
    }()

    init() {
        let savedURL = UserDefaults.standard.string(forKey: "serverURL")
        self.serverURL = savedURL ?? SyncController.defaultServer
        if let saved = UserDefaults.standard.object(forKey: "autoSync") as? Bool {
            self.autoSync = saved
        } else {
            self.autoSync = true
        }
        updateTimer()
    }

    // MARK: log

    func log(_ message: String) {
        let line = SyncController.timeFormatter.string(from: Date()) + " " + message
        print(line)
        logLines.append(line)
        if logLines.count > 400 {
            logLines.removeFirst(logLines.count - 400)
        }
    }

    func copyLog() {
        UIPasteboard.general.string = logLines.joined(separator: "\n")
    }

    // MARK: timer

    func setForeground(_ value: Bool) {
        let cameForward = value && !foreground
        foreground = value
        updateTimer()
        if cameForward && autoSync { syncNow() }
    }

    private func updateTimer() {
        timer?.invalidate()
        timer = nil
        guard autoSync, foreground else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 180, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.syncNow()
            }
        }
    }

    func syncNow() {
        if running { return }
        running = true
        Task { await runSync() }
    }

    // MARK: files

    private func pendingDir() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("pending", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func fileSize(_ url: URL) -> Int? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let n = attrs[.size] as? NSNumber else { return nil }
        return n.intValue
    }

    private func pendingFiles() -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: pendingDir(),
                                                                 includingPropertiesForKeys: nil)) ?? []
        return urls
            .filter { $0.lastPathComponent.hasSuffix(".asr") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func uploadedNames() -> Set<String> {
        return Set(defaults.stringArray(forKey: "uploadedNames") ?? [])
    }

    private func markUploaded(_ name: String) {
        var set = uploadedNames()
        set.insert(name)
        defaults.set(Array(set), forKey: "uploadedNames")
    }

    private func updateRow(_ name: String, _ state: RowState) {
        if let i = rows.firstIndex(where: { $0.name == name }) {
            rows[i].state = state
        }
    }

    // MARK: sync

    private func runSync() async {
        running = true
        UIApplication.shared.isIdleTimerDisabled = true
        log("=== Синхронизация ===")
        let info = Bundle.main.infoDictionary
        let shortVersion = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        log("Версия на приложението: \(shortVersion) (\(build))")
        let result = await performSync()
        UIApplication.shared.isIdleTimerDisabled = false
        running = false
        status = "Готово"
        lastSyncText = SyncController.dateTimeFormatter.string(from: Date()) + " — " + result
        log("Резултат: \(result)")
    }

    private func performSync() async -> String {
        let uploader = Uploader(base: serverURL)

        status = "Проверка на сървъра"
        var serverUp = await uploader.health()
        log(serverUp ? "Сървърът е достъпен" : "Сървърът не е достъпен")

        var uploadOk = 0
        var uploadFail = 0
        if serverUp {
            status = "Качвам чакащи файлове"
            let r = await uploadPending(uploader)
            uploadOk += r.ok
            uploadFail += r.fail
        }

        let session = CardSession(log: { [weak self] message in
            self?.log(message)
        })
        var outcome = BleOutcome()
        var bleError: String?
        do {
            outcome = try await bleStage(session: session, uploader: uploader, serverUp: serverUp)
            serverUp = outcome.serverUp
        } catch {
            bleError = error.localizedDescription
            log("BLE грешка: \(error.localizedDescription)")
        }
        await session.disconnect()

        if !outcome.cardFound {
            status = "Картата не е намерена (далеч е, изключена е или PC-то е свързано с нея)"
            return "Картата не е намерена (далеч е, изключена е или PC-то е свързано с нея)"
        }

        if serverUp {
            status = "Качвам файлове"
            let r = await uploadPending(uploader)
            uploadOk += r.ok
            uploadFail += r.fail
        }

        var parts: [String] = []
        if let e = bleError { parts.append("BLE грешка: \(e)") }
        parts.append("свалени \(outcome.downloaded)")
        if outcome.failed > 0 { parts.append("неуспешни \(outcome.failed)") }
        parts.append("качени \(uploadOk)")
        if uploadFail > 0 { parts.append("неуспешни качвания \(uploadFail)") }
        if !serverUp { parts.append("сървърът не е достъпен") }
        return parts.joined(separator: ", ")
    }

    private func bleStage(session: CardSession, uploader: Uploader, serverUp: Bool) async throws -> BleOutcome {
        var outcome = BleOutcome()
        outcome.serverUp = serverUp

        status = "Търся картата"
        let preferred = defaults.string(forKey: "cardUUID").flatMap { UUID(uuidString: $0) }
        guard let card = try await session.findCard(preferred: preferred) else {
            outcome.cardFound = false
            return outcome
        }
        defaults.set(card.id.uuidString, forKey: "cardUUID")

        status = "Свързвам се с картата"
        try await session.connectAndOpen()

        status = "Информация за картата"
        let info = try await session.deviceInfo()
        let charging = info.isCharging ? "зарежда се" : "не се зарежда"
        cardText = "\(card.name) · SN \(card.serial) · батерия \(info.battery)% · \(charging)"
        log("Карта: \(cardText) (\(info.tailText))")

        status = "Списък със записи"
        let files = try await session.listFiles()
        log("Файлове на картата: \(files.count)")

        try await session.selectBleChannel()

        let ordered = files.sorted { $0.name < $1.name }
        let dir = pendingDir()
        let uploaded = uploadedNames()
        var newRows: [FileRow] = []
        for f in ordered {
            let size = f.size ?? f.estimatedSize
            newRows.append(FileRow(name: f.name, durationS: f.durationS, size: size, state: .unknown))
        }
        rows = newRows

        var needed: [FileEntry] = []
        var neededNames: Set<String>? = nil
        if outcome.serverUp {
            status = "Питам сървъра кои липсват"
            do {
                let list = ordered.map { (name: $0.name, size: $0.size ?? $0.estimatedSize) }
                let missing = try await uploader.missing(files: list)
                neededNames = Set(missing)
                log("Сървърът няма \(missing.count) от \(ordered.count)")
            } catch {
                outcome.serverUp = false
                log("/missing не успя (\(error.localizedDescription)), работя офлайн")
            }
        }
        for f in ordered {
            if let names = neededNames {
                if names.contains(f.name) {
                    needed.append(f)
                } else {
                    updateRow(f.name, .onServer)
                }
            } else if uploaded.contains(f.name) {
                updateRow(f.name, .onServer)
            } else {
                needed.append(f)
            }
        }
        for f in needed {
            updateRow(f.name, .needed)
        }

        let total = needed.count
        var index = 0
        for f in needed {
            index += 1
            if session.disconnected {
                log("Връзката е прекъсната, спирам сваляне")
                break
            }
            let dest = dir.appendingPathComponent(f.name)
            let expected = f.size
            if let existing = fileSize(dest), existing == (expected ?? f.estimatedSize) {
                log("\(f.name) вече е свален и чака качване")
                updateRow(f.name, .pendingUpload)
                continue
            }
            status = "Свалям \(f.name) (\(index)/\(total))"
            updateRow(f.name, .downloading(0))
            let totalBytes = max(1, expected ?? f.estimatedSize)
            var lastUI = Date.distantPast
            do {
                try await session.fetch(name: f.name, expectedSize: expected, dest: dest) { [weak self] n in
                    let now = Date()
                    if now.timeIntervalSince(lastUI) < 0.25 { return }
                    lastUI = now
                    let pct = min(100, n * 100 / totalBytes)
                    self?.updateRow(f.name, .downloading(pct))
                }
                outcome.downloaded += 1
                updateRow(f.name, .pendingUpload)
                log("Свален \(f.name)")
            } catch {
                outcome.failed += 1
                updateRow(f.name, .failed(error.localizedDescription))
                log("Грешка при \(f.name): \(error.localizedDescription)")
                log("Спирам свалянето след грешка; останалите при следващата синхронизация")
                break
            }
        }
        return outcome
    }

    private func uploadPending(_ uploader: Uploader) async -> (ok: Int, fail: Int) {
        var ok = 0
        var fail = 0
        for url in pendingFiles() {
            let name = url.lastPathComponent
            let size = fileSize(url) ?? 0
            updateRow(name, .uploading)
            do {
                let r = try await uploader.upload(fileURL: url, name: name, size: size)
                switch r {
                case .stored, .exists:
                    try? FileManager.default.removeItem(at: url)
                    markUploaded(name)
                    updateRow(name, .uploaded)
                    ok += 1
                    log("Качен \(name)")
                case .conflict:
                    updateRow(name, .failed("конфликт (409)"))
                    fail += 1
                    log("Конфликт при \(name) (409), файлът остава локално")
                case .failed(let code):
                    updateRow(name, .failed("HTTP \(code)"))
                    fail += 1
                    log("Качването на \(name) върна HTTP \(code)")
                }
            } catch {
                updateRow(name, .failed(error.localizedDescription))
                fail += 1
                log("Качването на \(name) не успя: \(error.localizedDescription)")
            }
        }
        return (ok, fail)
    }
}
