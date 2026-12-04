import Foundation

enum ServerListLoad: Equatable {
    case first
    case more
}

final class RecordingsCacheStore {
    private let dir: URL
    private let queue = DispatchQueue(label: "opencardmic.recordings-cache", qos: .utility)

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        dir = base.appendingPathComponent("OpenCardMic", isDirectory: true)
            .appendingPathComponent("recordings", isDirectory: true)
    }

    func load<T: Decodable>(_ type: T.Type, file: String) -> T? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(file)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    func save<T: Encodable>(_ value: T, file: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        let dir = self.dir
        queue.async {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: dir.appendingPathComponent(file), options: .atomic)
        }
    }

    func remove(file: String) {
        let url = dir.appendingPathComponent(file)
        queue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

extension SyncController {
    private static let deviceListingsFile = "device-listings.json"
    private static let serverListFile = "server-list.json"
    private static let serverPageSize = 100

    // MARK: persistence

    func loadRecordingsCache() {
        let known = Set(pairedCards.map { $0.serial })
        let stored = recordingsStore.load([String: DeviceListing].self, file: SyncController.deviceListingsFile) ?? [:]
        deviceListings = stored.filter { known.contains($0.key) }
        if let cfg = serverConfig,
           let cache = recordingsStore.load(ServerListCache.self, file: SyncController.serverListFile),
           cache.serverKey == ServerKey.normalizedURL(cfg.url) {
            serverCache = cache
        } else {
            serverCache = nil
            recordingsStore.remove(file: SyncController.serverListFile)
        }
        publishServerListStatus()
        rebuildListRows()
        startListPoll()
    }

    func saveDeviceListings() {
        recordingsStore.save(deviceListings, file: SyncController.deviceListingsFile)
    }

    private func saveServerCache() {
        if let cache = serverCache {
            recordingsStore.save(cache, file: SyncController.serverListFile)
        } else {
            recordingsStore.remove(file: SyncController.serverListFile)
        }
    }

    // MARK: device listing

    func recordDeviceListing(serial: String, files: [FileEntry]) {
        var seen = Set<String>()
        let list = files
            .filter { RecordingFilename.isValid($0.name) && seen.insert($0.name).inserted }
            .sorted { $0.name < $1.name }
            .map { DeviceFile(name: $0.name, size: $0.size ?? $0.estimatedSize, durationS: $0.durationS) }
        deviceListings[serial] = DeviceListing(serial: serial, checkedAt: Date(), files: list)
    }

    func removeFromDeviceListing(serial: String, name: String) {
        guard var listing = deviceListings[serial], listing.contains(name) else { return }
        listing.remove(name: name)
        deviceListings[serial] = listing
    }

    // MARK: unified list

    func scheduleListRebuild() {
        if UIFixture.active { return }
        if listRebuildPending { return }
        listRebuildPending = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard let self = self else { return }
            self.listRebuildPending = false
            self.rebuildListRows()
        }
    }

    func rebuildListRows() {
        let keys = serverKeys()
        let store = receipts
        let merged = UnifiedList.merge(selectedSerial: selectedSerial,
                                       rows: rows,
                                       running: running,
                                       device: selectedSerial.flatMap { deviceListings[$0] },
                                       pending: inventory.all.map { (id: $0.id, size: $0.size) },
                                       server: serverConfig == nil ? nil : serverCache,
                                       confirmed: confirmedOnServer,
                                       receipt: { store.contains(servers: keys, serial: $0, name: $1, size: $2) })
        if merged != listRows { listRows = merged }
    }

    // MARK: server list

    func publishServerListStatus() {
        let status = ServerListStatus(loadingFirst: serverListLoad == .first,
                                      loadingMore: serverListLoad == .more,
                                      lastRefreshFailed: serverCache?.lastRefreshFailed ?? false,
                                      loadMoreFailed: serverLoadMoreFailed,
                                      fetchedAt: serverCache?.fetchedAt,
                                      hasMore: serverCache?.canLoadMore ?? false,
                                      hasCache: serverCache.map { $0.fetchedAt != nil || !$0.items.isEmpty } ?? false)
        if status != serverList { serverList = status }
    }

    func resetServerList(keepCache: Bool) {
        serverListSeq += 1
        serverListTask?.cancel()
        serverListTask = nil
        serverListLoad = nil
        serverListDirty = false
        serverLoadMoreFailed = false
        if !keepCache {
            serverCache = nil
            confirmedOnServer = []
            saveServerCache()
        }
        publishServerListStatus()
    }

    func refreshServerList() {
        guard serverConfig != nil else { return }
        if serverListLoad == .first {
            serverListDirty = true
            return
        }
        serverListTask?.cancel()
        startServerListLoad(.first)
    }

    func loadMoreServerRecordings(retry: Bool = false) {
        guard serverConfig != nil, serverListLoad == nil, serverCache?.canLoadMore == true else { return }
        if serverLoadMoreFailed && !retry { return }
        serverLoadMoreFailed = false
        startServerListLoad(.more)
    }

    func refreshServerListAndWait() async {
        refreshServerList()
        while let task = serverListTask {
            await task.value
        }
    }

    var deviceCheckedAt: Date? {
        return selectedSerial.flatMap { deviceListings[$0]?.checkedAt }
    }

    private func startServerListLoad(_ kind: ServerListLoad) {
        serverListSeq += 1
        let seq = serverListSeq
        serverListLoad = kind
        if kind == .first {
            serverLoadMoreFailed = false
            listPoll.noteRefresh(at: Date())
        }
        publishServerListStatus()
        serverListTask = Task { [weak self] in
            await self?.performServerListLoad(kind, seq: seq)
        }
    }

    private func performServerListLoad(_ kind: ServerListLoad, seq: Int) async {
        guard let cfg = serverConfig else {
            finishServerListLoad(seq: seq)
            return
        }
        let key = ServerKey.normalizedURL(cfg.url)
        let snapshot = confirmedOnServer
        var cursor: String?
        if kind == .more {
            guard let cache = serverCache, cache.serverKey == key, cache.canLoadMore else {
                finishServerListLoad(seq: seq)
                return
            }
            cursor = cache.nextCursor
        }
        var result: ServerListResult?
        meter.noteRequest(.list)
        do {
            result = try await Uploader(config: cfg).phoneRecordings(limit: SyncController.serverPageSize, cursor: cursor)
        } catch {
            if !isCancellationError(error) { log("Recordings list failed: \(error.localizedDescription)") }
        }
        guard seq == serverListSeq, let current = serverConfig, ServerKey.normalizedURL(current.url) == key else { return }

        var failed = false
        switch result {
        case .some(.page(let items, let next, let more)):
            if kind == .first {
                var cache = serverCache?.serverKey == key ? serverCache! : ServerListCache(serverKey: key)
                cache.applyFirstPage(items: items, nextCursor: next, hasMore: more, at: Date())
                serverCache = cache
                confirmedOnServer.subtract(snapshot)
            } else if var cache = serverCache, let cur = cursor,
                      cache.appendPage(items: items, nextCursor: next, hasMore: more, after: cur) {
                serverCache = cache
            }
            serverLoadMoreFailed = false
        case .some(.unauthorized):
            markServerUnauthorized()
            log("Recordings list: wrong server key (401)")
            failed = true
        case .some(.other(let code)):
            log("Recordings list: server answered \(code)")
            failed = true
        case .some(.malformed):
            log("Recordings list: unexpected response")
            failed = true
        case .none:
            failed = true
        }
        if failed {
            if kind == .first {
                var cache = serverCache?.serverKey == key ? serverCache! : ServerListCache(serverKey: key)
                cache.markRefreshFailed()
                serverCache = cache
            } else {
                serverLoadMoreFailed = true
            }
        }
        saveServerCache()
        finishServerListLoad(seq: seq)
    }

    private func finishServerListLoad(seq: Int) {
        guard seq == serverListSeq else { return }
        serverListLoad = nil
        serverListTask = nil
        publishServerListStatus()
        if serverListDirty {
            serverListDirty = false
            refreshServerList()
        }
    }
}
