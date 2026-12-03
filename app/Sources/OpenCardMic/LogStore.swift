import Foundation
import SwiftUI
import UIKit

/// Owns the bounded log. It is its own observable object, so appending a line never invalidates Home or
/// Settings; the Logs screen alone observes it, and snapshots are published at most every 250 ms while visible.
@MainActor
final class LogStore: ObservableObject {
    @Published private(set) var entries: [LogEntry] = []

    private var buffer = LogBuffer()
    private var visible = false
    private var dirty = false
    private var scheduled = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var isEmpty: Bool { return buffer.entries.isEmpty }

    func append(_ message: String) {
        let line = LogStore.timeFormatter.string(from: Date()) + " " + message
        #if DEBUG
        print(LogRedactor.redact(line))
        #endif
        buffer.append(line)
        dirty = true
        if visible { schedulePublish() }
    }

    func setVisible(_ value: Bool) {
        visible = value
        if value { publishNow() }
    }

    /// The current lines for the log shipper (the published `entries` only update while the Logs screen is visible).
    func entries(forShipping: Bool) -> [LogEntry] {
        return buffer.entries
    }

    func exportText() -> String {
        return buffer.joined
    }

    func copy() {
        UIPasteboard.general.string = exportText()
    }

    private func schedulePublish() {
        if scheduled { return }
        scheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            self?.scheduled = false
            self?.publishNow()
        }
    }

    private func publishNow() {
        guard dirty || entries.count != buffer.entries.count else { return }
        dirty = false
        entries = buffer.entries
    }
}

/// High-frequency download progress lives in its own object so settings and logs never re-render with it.
@MainActor
final class TransferModel: ObservableObject {
    @Published var value: TransferProgress?
}
