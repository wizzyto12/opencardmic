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

/// Proof that the server acknowledged a recording: scoped by server, device, file name and size, with the
/// SHA-256 of the exact bytes the phone uploaded when known. A size-only `/v1/missing` answer is never proof,
/// and a receipt without a digest is never enough to delete anything from the device.
struct ReceiptStore {
    static let maxEntries = 3000
    static let legacySize = 0

    private(set) var entries: [String]
    private var set: Set<String>
    private var shas: [String: String]

    private static func split(_ entry: String) -> (key: String, sha: String?) {
        let parts = entry.split(separator: "|", omittingEmptySubsequences: false)
        if parts.count == 5 {
            return (parts[0..<4].joined(separator: "|"), String(parts[4]))
        }
        return (entry, nil)
    }

    init(entries: [String] = []) {
        let trimmed = entries.count > ReceiptStore.maxEntries
            ? Array(entries.suffix(ReceiptStore.maxEntries)) : entries
        self.entries = trimmed
        var keys = Set<String>()
        var map: [String: String] = [:]
        for e in trimmed {
            let (k, sha) = ReceiptStore.split(e)
            keys.insert(k)
            if let sha = sha, DigestHeader.isValidHex(sha) { map[k] = sha }
        }
        self.set = keys
        self.shas = map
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

    /// The upload digest for this exact (server, device, name, size), if one was recorded.
    func sha256(servers: [String], serial: String, name: String, size: Int) -> String? {
        for s in servers {
            if let sha = shas[ReceiptStore.key(server: s, serial: serial, name: name, size: size)] { return sha }
        }
        return nil
    }

    @discardableResult
    mutating func add(server: String, serial: String, name: String, size: Int, sha256: String? = nil) -> Bool {
        let k = ReceiptStore.key(server: server, serial: serial, name: name, size: size)
        let digest = sha256.flatMap { DigestHeader.value($0) }
        if set.contains(k) {
            guard let d = digest, shas[k] != d else { return false }
            shas[k] = d
            if let i = entries.firstIndex(where: { ReceiptStore.split($0).key == k }) {
                entries[i] = k + "|" + d
            }
            return true
        }
        entries.append(digest.map { k + "|" + $0 } ?? k)
        set.insert(k)
        if let d = digest { shas[k] = d }
        if entries.count > ReceiptStore.maxEntries {
            let drop = entries.count - ReceiptStore.maxEntries
            for old in entries.prefix(drop) {
                let key = ReceiptStore.split(old).key
                set.remove(key)
                shas[key] = nil
            }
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
        shas = [:]
    }
}
