import Foundation

// MARK: server list

struct ServerRecording: Codable, Equatable {
    let id: String
    let name: String
    let size: Int
    let durationS: Int?
    let audioReady: Bool
    /// Additive: "card" or "live". Missing (older server, older cache) means a card recording.
    var source: String? = nil
    /// Additive gap statistics of a live recording.
    var live: ServerLiveInfo? = nil

    var isLive: Bool { return source == "live" || RecordingName.isLive(name) }
}

struct ServerLiveInfo: Codable, Equatable {
    var gaps: Int
    var gapMs: Int
    var interrupted: Bool
}

enum ServerListResult: Equatable {
    case page(items: [ServerRecording], nextCursor: String?, hasMore: Bool)
    case unauthorized
    case other(Int)
    case malformed
}

enum ServerListParser {
    /// `GET /v1/phone/recordings` response → result. The top-level shape must be exact; individual items that
    /// fail validation are dropped so one bad row cannot hide the rest.
    static func parse(status: Int, body: Data) -> ServerListResult {
        switch status {
        case 200:
            guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
                  let raw = obj["items"] as? [Any],
                  let hasMore = jsonBool(obj["has_more"]) else { return .malformed }
            var cursor: String?
            switch obj["next_cursor"] {
            case .none, .some(is NSNull):
                cursor = nil
            case .some(let v):
                guard let s = v as? String else { return .malformed }
                cursor = s.isEmpty ? nil : s
            }
            if hasMore && cursor == nil { return .malformed }
            var items: [ServerRecording] = []
            items.reserveCapacity(raw.count)
            for entry in raw {
                if let item = item(entry) { items.append(item) }
            }
            return .page(items: items, nextCursor: cursor, hasMore: hasMore)
        case 401:
            return .unauthorized
        default:
            return .other(status)
        }
    }

    static func jsonBool(_ value: Any?) -> Bool? {
        guard let n = value as? NSNumber else { return nil }
        #if canImport(Darwin)
        guard CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        #else
        guard String(cString: n.objCType) == "c" else { return nil }
        #endif
        return n.boolValue
    }

    static func isValidID(_ s: String) -> Bool {
        let b = Array(s.utf8)
        guard b.count == 36 else { return false }
        for (i, c) in b.enumerated() {
            if i == 8 || i == 13 || i == 18 || i == 23 {
                if c != 0x2D { return false }
            } else if !((c >= 0x30 && c <= 0x39) || (c >= 0x61 && c <= 0x66)) {
                return false
            }
        }
        return true
    }

    private static func item(_ any: Any) -> ServerRecording? {
        guard let o = any as? [String: Any],
              let id = o["id"] as? String, isValidID(id),
              let name = o["name"] as? String, InlinePlaybackRules.cacheFileName(for: name) != nil,
              let size = o["size"] as? Int, size >= 0,
              let ready = jsonBool(o["audio_ready"]) else { return nil }
        var duration: Int?
        switch o["duration_sec"] {
        case .none, .some(is NSNull):
            duration = nil
        case .some(let v):
            guard let n = v as? NSNumber else { return nil }
            let d = n.doubleValue
            guard d.isFinite, d >= 0, d < 1e9 else { return nil }
            duration = Int(d.rounded())
        }
        var source: String?
        if let raw = o["source"] as? String, raw == "card" || raw == "live" { source = raw }
        var live: ServerLiveInfo?
        if let l = o["live"] as? [String: Any] {
            live = ServerLiveInfo(gaps: (l["gaps"] as? Int) ?? 0, gapMs: (l["gap_ms"] as? Int) ?? 0,
                                  interrupted: jsonBool(l["interrupted"]) ?? false)
        }
        return ServerRecording(id: id, name: name, size: size, durationS: duration, audioReady: ready, source: source, live: live)
    }
}

struct ServerListCache: Codable, Equatable {
    static let maxItems = 2000

    var serverKey: String
    var fetchedAt: Date?
    var lastRefreshFailed: Bool
    var items: [ServerRecording]
    var nextCursor: String?
    var hasMore: Bool

    init(serverKey: String) {
        self.serverKey = serverKey
        self.fetchedAt = nil
        self.lastRefreshFailed = false
        self.items = []
        self.nextCursor = nil
        self.hasMore = false
    }

    var canLoadMore: Bool { return hasMore && nextCursor != nil }

    var oldestLoadedName: String? {
        return items.map { $0.name }.min()
    }

    /// True when the loaded list can say a recording is absent from the server: a successful fetch happened and
    /// the name falls inside the loaded window (or the whole list is loaded).
    func isAuthoritative(for name: String) -> Bool {
        return isAuthoritative(for: name, oldest: hasMore ? oldestLoadedName : nil)
    }

    /// Same answer with `oldest` (`oldestLoadedName`) computed by the caller once for many names; only read when `hasMore`.
    func isAuthoritative(for name: String, oldest: String?) -> Bool {
        guard fetchedAt != nil else { return false }
        if !hasMore { return true }
        guard let oldest = oldest else { return false }
        return name >= oldest
    }

    /// The fresh page replaces the newest part of the list. When it has more pages, previously loaded items older
    /// than the page's oldest name are kept together with their cursor and `hasMore`, so a refresh never shrinks
    /// what the user already scrolled through.
    mutating func applyFirstPage(items page: [ServerRecording], nextCursor: String?, hasMore: Bool, at date: Date) {
        var merged = page
        var cursor = nextCursor
        var more = hasMore
        if hasMore, let oldest = page.map({ $0.name }).min() {
            let kept = items.filter { $0.name < oldest }
            if !kept.isEmpty {
                merged += kept
                cursor = self.nextCursor
                more = self.hasMore
            }
        }
        items = ServerListCache.dedupe(merged)
        self.nextCursor = cursor
        self.hasMore = more
        fetchedAt = date
        lastRefreshFailed = false
        enforceCap()
    }

    @discardableResult
    mutating func appendPage(items page: [ServerRecording], nextCursor: String?, hasMore: Bool,
                             after cursor: String) -> Bool {
        guard self.nextCursor == cursor else { return false }
        items = ServerListCache.dedupe(items + page)
        self.nextCursor = nextCursor
        self.hasMore = hasMore
        enforceCap()
        return true
    }

    mutating func markRefreshFailed() {
        lastRefreshFailed = true
    }

    private mutating func enforceCap() {
        guard items.count > ServerListCache.maxItems else { return }
        items = Array(items.prefix(ServerListCache.maxItems))
        nextCursor = nil
        hasMore = true
    }

    static func dedupe(_ list: [ServerRecording]) -> [ServerRecording] {
        var seen = Set<String>()
        var out: [ServerRecording] = []
        out.reserveCapacity(list.count)
        for r in list where seen.insert(r.id).inserted { out.append(r) }
        return out
    }
}

struct ServerListStatus: Equatable {
    var loadingFirst = false
    var loadingMore = false
    var lastRefreshFailed = false
    var loadMoreFailed = false
    var fetchedAt: Date?
    var hasMore = false
    var hasCache = false
}

// MARK: device listing

struct DeviceFile: Codable, Equatable {
    let name: String
    let size: Int
    let durationS: Int
}

/// The last successful inventory of one device. A device that has never been listed has none, which means
/// "unknown", never "empty".
struct DeviceListing: Codable, Equatable {
    var serial: String
    var checkedAt: Date
    var files: [DeviceFile]

    func contains(_ name: String) -> Bool {
        return files.contains { $0.name == name }
    }

    mutating func remove(name: String) {
        files.removeAll { $0.name == name }
    }
}

// MARK: unified rows

enum Transfer: Equatable {
    case none
    case queuedDownload
    case downloading(Double)
    case queuedUpload
    case uploading
}

struct UnifiedRow: Identifiable, Equatable {
    let id: String
    let name: String
    let date: Date?
    let durationS: Int
    let size: Int
    let onDevice: Bool
    let onPhone: Bool
    let onServer: Bool
    let serverID: String?
    let transfer: Transfer
    let failure: String?
    let playable: Bool
    let fromSelectedDevice: Bool
    /// A recording saved from a live session (`-live` name or source live on the server).
    var isLive: Bool = false
}

enum UnifiedList {
    private struct Local {
        let serial: String
        let name: String
        var sizes: [Int] = []
        var durationS = 0
        var state: RecordingState?
        var onDevice = false
        var onPhone = false

        var key: String { return serial + "/" + name }
    }

    /// Merges what is on the selected device, on this phone and on the server into one list.
    ///
    /// Identity: the server stores no device serial, so a server item belongs to a local entry when the names are
    /// equal and either the sizes are equal or a stored upload receipt for that serial, name and the server's size
    /// exists. Each side matches at most once; the selected device wins a tie.
    ///
    /// Authority: a successful server list is the truth for names inside its loaded window, so a recording
    /// deleted on the server stops showing as stored there. Outside the window (or before any successful fetch)
    /// row state and `confirmed` (uploaded since the last successful fetch) decide.
    static func merge(selectedSerial: String?,
                      rows: [RecordingRow],
                      running: Bool,
                      device: DeviceListing?,
                      pending: [(id: RecordingID, size: Int)],
                      server: ServerListCache?,
                      confirmed: Set<String>,
                      receipt: (_ serial: String, _ name: String, _ size: Int) -> Bool) -> [UnifiedRow] {
        var locals: [String: Local] = [:]
        var order: [String] = []
        let oldestLoaded = (server?.hasMore ?? false) ? server?.oldestLoadedName : nil
        var dates = NameDateCache()

        func entry(_ serial: String, _ name: String) -> String {
            let key = serial + "/" + name
            if locals[key] == nil {
                locals[key] = Local(serial: serial, name: name)
                order.append(key)
            }
            return key
        }

        let deviceFiles = (device != nil && device?.serial == selectedSerial) ? device : nil
        for r in rows {
            let key = entry(r.cardSerial, r.name)
            if locals[key]?.state != nil { continue }
            locals[key]?.state = r.state
            locals[key]?.sizes.append(r.size)
            locals[key]?.durationS = r.durationS
            if case .failed = r.state, r.cardSerial == selectedSerial, !RecordingFilename.isValid(r.name) {
                locals[key]?.onDevice = true
            }
        }
        if let serial = selectedSerial, let d = deviceFiles {
            for f in d.files {
                let key = entry(serial, f.name)
                locals[key]?.onDevice = true
                locals[key]?.sizes.append(f.size)
                if locals[key]?.durationS == 0 { locals[key]?.durationS = f.durationS }
            }
        }
        for p in pending {
            let key = entry(p.id.cardSerial, p.id.name)
            locals[key]?.onPhone = true
            locals[key]?.sizes.append(p.size)
            if locals[key]?.durationS == 0 { locals[key]?.durationS = p.size / 4000 }
        }

        var byName: [String: [String]] = [:]
        for key in order {
            if let l = locals[key] { byName[l.name, default: []].append(key) }
        }
        for name in byName.keys {
            byName[name]?.sort { a, b in
                let la = locals[a]!, lb = locals[b]!
                let sa = la.serial == selectedSerial, sb = lb.serial == selectedSerial
                if sa != sb { return sa }
                return la.serial < lb.serial
            }
        }

        var matched: [String: ServerRecording] = [:]
        var serverOnly: [ServerRecording] = []
        for item in server?.items ?? [] {
            var found: String?
            for key in byName[item.name] ?? [] where matched[key] == nil {
                guard let l = locals[key] else { continue }
                if l.sizes.contains(item.size) || receipt(l.serial, l.name, item.size) {
                    found = key
                    break
                }
            }
            if let key = found {
                matched[key] = item
            } else {
                serverOnly.append(item)
            }
        }

        var out: [UnifiedRow] = []
        out.reserveCapacity(order.count + serverOnly.count)
        for key in order {
            guard let l = locals[key] else { continue }
            let item = matched[key]
            let stateOnServer: Bool
            switch l.state {
            case .some(.onServer), .some(.uploaded): stateOnServer = true
            default: stateOnServer = false
            }
            let authoritative = server?.isAuthoritative(for: l.name, oldest: oldestLoaded) ?? false
            let onServer = item != nil || confirmed.contains(key) || (!authoritative && stateOnServer)
            var transfer = Transfer.none
            var failure: String?
            switch l.state {
            case .some(.downloading(let p)): transfer = .downloading(p)
            case .some(.uploading): transfer = .uploading
            case .some(.waiting): transfer = running ? .queuedDownload : .none
            case .some(.pendingUpload): transfer = running ? .queuedUpload : .none
            case .some(.failed(let msg)): failure = msg
            default: break
            }
            let size = l.sizes.first ?? 0
            let duration = l.durationS > 0 ? l.durationS : (item?.durationS ?? 0)
            out.append(UnifiedRow(id: key,
                                  name: l.name,
                                  date: dates.date(l.name),
                                  durationS: duration,
                                  size: size,
                                  onDevice: l.onDevice,
                                  onPhone: l.onPhone,
                                  onServer: onServer,
                                  serverID: item?.id,
                                  transfer: transfer,
                                  failure: failure,
                                  playable: onServer
                                      && InlinePlaybackRules.cacheFileName(for: l.name, date: dates.date(l.name)) != nil
                                      && (item?.audioReady ?? true),
                                  fromSelectedDevice: l.serial == selectedSerial))
        }
        for item in serverOnly {
            out.append(UnifiedRow(id: item.id,
                                  name: item.name,
                                  date: dates.date(item.name),
                                  durationS: item.durationS ?? item.size / 4000,
                                  size: item.size,
                                  onDevice: false,
                                  onPhone: false,
                                  onServer: true,
                                  serverID: item.id,
                                  transfer: .none,
                                  failure: nil,
                                  playable: item.audioReady,
                                  fromSelectedDevice: false,
                                  isLive: item.isLive))
        }
        out.sort { a, b in
            switch (a.date, b.date) {
            case (.some(let x), .some(let y)) where x != y: return x > y
            case (.some, .none): return true
            case (.none, .some): return false
            default: break
            }
            if a.name != b.name { return a.name > b.name }
            return a.id < b.id
        }
        return out
    }
}

/// Parses recording-name dates once per name (and builds the calendar once) during a merge.
struct NameDateCache {
    private let calendar = RecordingName.deviceCalendar
    private var cache: [String: Date?] = [:]
    private(set) var parses = 0

    mutating func date(_ name: String) -> Date? {
        if let hit = cache[name] { return hit }
        parses += 1
        let d = RecordingName.date(from: name, calendar: calendar)
        cache[name] = .some(d)
        return d
    }
}
