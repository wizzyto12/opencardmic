import Foundation

enum ServerKey {
    static func normalizedURL(_ url: String) -> String {
        var s = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while s.hasSuffix("/") { s.removeLast() }
        return "url:" + s
    }

    /// Keys under which receipts for this server may be filed: the server's own id (preferred) and its URL.
    static func keys(url: String, serverID: String?) -> [String] {
        var out: [String] = []
        if let id = serverID, !id.isEmpty { out.append("id:" + id) }
        out.append(normalizedURL(url))
        return out
    }
}

/// Proof that the server acknowledged a recording: scoped by server, device, file name and size.
/// A size-only `/v1/missing` answer is never treated as proof.
struct ReceiptStore {
    static let maxEntries = 3000
    static let legacySize = 0

    private(set) var entries: [String]
    private var set: Set<String>

    init(entries: [String] = []) {
        let trimmed = entries.count > ReceiptStore.maxEntries
            ? Array(entries.suffix(ReceiptStore.maxEntries)) : entries
        self.entries = trimmed
        self.set = Set(trimmed)
    }

    static func key(server: String, serial: String, name: String, size: Int) -> String {
        let s = server.replacingOccurrences(of: "|", with: "%7C")
        return [s, serial, name, String(size)].joined(separator: "|")
    }

    func contains(servers: [String], serial: String, name: String, size: Int) -> Bool {
        for s in servers {
            if set.contains(ReceiptStore.key(server: s, serial: serial, name: name, size: size)) { return true }
            if set.contains(ReceiptStore.key(server: s, serial: serial, name: name, size: ReceiptStore.legacySize)) {
                return true
            }
        }
        return false
    }

    @discardableResult
    mutating func add(server: String, serial: String, name: String, size: Int) -> Bool {
        let k = ReceiptStore.key(server: server, serial: serial, name: name, size: size)
        if set.contains(k) { return false }
        entries.append(k)
        set.insert(k)
        if entries.count > ReceiptStore.maxEntries {
            let drop = entries.count - ReceiptStore.maxEntries
            for old in entries.prefix(drop) { set.remove(old) }
            entries.removeFirst(drop)
        }
        return true
    }

    /// Old name-only caches (uploaded by this app for the current server) become size-less receipts.
    mutating func migrateLegacy(names: [String], server: String, serial: String) {
        for n in names where RecordingFilename.isValid(n) {
            add(server: server, serial: serial, name: n, size: ReceiptStore.legacySize)
        }
    }

    mutating func removeAll() {
        entries = []
        set = []
    }
}
