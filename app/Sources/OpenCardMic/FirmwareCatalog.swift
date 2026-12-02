import Foundation

/// Asks the server which firmware fits a device and downloads it. A package is used only after its size, SHA-256 and
/// MD5 all match the manifest; the cache key is the SHA-256, so a verified file is never fetched twice.
struct FirmwareCatalog {
    let base: String
    let token: String

    init(config: ServerConfig) {
        self.base = config.url
        self.token = config.token
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private static let originGuard = OriginGuard()

    static var cacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("firmware", isDirectory: true)
    }

    private func request(_ segments: [String], query: [(String, String)] = []) throws -> URLRequest {
        guard let url = ServerEndpoint.url(base: base, segments: segments, query: query) else {
            throw SyncFailure("Invalid server address")
        }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return req
    }

    /// The release the server offers for this device, or nil when there is none. Throws on transport or server errors.
    func latest(serial: String, version: FirmwareVersion) async throws -> FirmwareRelease? {
        var req = try request(["v1", "phone", "firmware", "latest"],
                              query: [("serial", serial), ("version", version.description)])
        req.timeoutInterval = 15
        do {
            let (data, resp) = try await FirmwareCatalog.session.data(for: req, delegate: FirmwareCatalog.originGuard)
            guard let http = resp as? HTTPURLResponse else { throw SyncFailure("No HTTP response") }
            guard http.statusCode == 200 else { throw SyncFailure("Server answered \(http.statusCode)") }
            return try JSONDecoder().decode(FirmwareLatestResponse.self, from: data).release
        } catch {
            if isCancellationError(error) { throw CancellationError() }
            throw error
        }
    }

    /// Returns the verified local file for a part, downloading (and resuming) it when needed.
    /// `progress` reports 0...1 for this part, from a background context.
    func file(for part: FirmwarePart,
              release: FirmwareRelease,
              progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        do {
            return try await download(part: part, release: release, progress: progress, retriedFromScratch: false)
        } catch {
            if isCancellationError(error) { throw CancellationError() }
            if error is SyncFailure { throw error }
            throw SyncFailure("Download failed")
        }
    }

    private func download(part: FirmwarePart,
                          release: FirmwareRelease,
                          progress: @escaping @Sendable (Double) -> Void,
                          retriedFromScratch: Bool) async throws -> URL {
        let fm = FileManager.default
        let dir = FirmwareCatalog.cacheDirectory
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let final = dir.appendingPathComponent(part.sha256.lowercased() + ".bin")
        let partial = dir.appendingPathComponent(part.sha256.lowercased() + ".partial")

        if fm.fileExists(atPath: final.path) {
            if FirmwareFileCheck.verify(final, part: part) {
                progress(1)
                return final
            }
            try? fm.removeItem(at: final)
        }

        var offset = 0
        if let attrs = try? fm.attributesOfItem(atPath: partial.path), let n = attrs[.size] as? NSNumber {
            offset = n.intValue
        }
        if offset > part.size {
            try? fm.removeItem(at: partial)
            offset = 0
        }

        if offset < part.size {
            var req = try request(["v1", "phone", "firmware", release.id, part.target.rawValue])
            req.timeoutInterval = 30
            if offset > 0 {
                req.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
                req.setValue("\"sha256:\(part.sha256.lowercased())\"", forHTTPHeaderField: "If-Range")
            }
            let (bytes, resp) = try await FirmwareCatalog.session.bytes(for: req, delegate: FirmwareCatalog.originGuard)
            guard let http = resp as? HTTPURLResponse else { throw SyncFailure("Download failed") }
            if http.statusCode == 416 && !retriedFromScratch {
                try? fm.removeItem(at: partial)
                return try await download(part: part, release: release, progress: progress, retriedFromScratch: true)
            }
            let resumed = http.statusCode == 206
                && (http.value(forHTTPHeaderField: "Content-Range") ?? "").hasPrefix("bytes \(offset)-")
            guard http.statusCode == 200 || resumed else { throw SyncFailure("Download failed") }
            if !resumed {
                offset = 0
                fm.createFile(atPath: partial.path, contents: nil)
            } else if !fm.fileExists(atPath: partial.path) {
                fm.createFile(atPath: partial.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: partial)
            defer { try? handle.close() }
            if resumed {
                try handle.seekToEnd()
            } else {
                try handle.truncate(atOffset: 0)
            }
            var received = offset
            var buffer = Data()
            buffer.reserveCapacity(64 * 1024)
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= 64 * 1024 {
                    try handle.write(contentsOf: buffer)
                    received += buffer.count
                    buffer.removeAll(keepingCapacity: true)
                    progress(min(1, Double(received) / Double(part.size)))
                }
            }
            if !buffer.isEmpty {
                try handle.write(contentsOf: buffer)
                received += buffer.count
            }
            try handle.synchronize()
            progress(min(1, Double(received) / Double(part.size)))
        }

        guard FirmwareFileCheck.verify(partial, part: part) else {
            try? fm.removeItem(at: partial)
            throw SyncFailure("Download failed")
        }
        try? fm.removeItem(at: final)
        try fm.moveItem(at: partial, to: final)
        progress(1)
        return final
    }

    /// Frees the cache once an update is finished or no longer needed.
    static func clearCache() {
        try? FileManager.default.removeItem(at: cacheDirectory)
    }
}
