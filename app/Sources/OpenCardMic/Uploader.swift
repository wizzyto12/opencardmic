import Foundation

enum UploadResult {
    case stored
    case exists
    case conflict
    case unauthorized
    case failed(Int)
}

enum ServerError: Error, LocalizedError {
    case unauthorized

    var errorDescription: String? {
        return "Грешен ключ"
    }
}

enum ServerHealth {
    case ok
    case unauthorized
    case unreachable
}

struct Uploader {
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

    private func makeURL(_ path: String) throws -> URL {
        var b = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while b.hasSuffix("/") {
            b.removeLast()
        }
        guard let url = URL(string: b + path) else {
            throw SyncFailure("Невалиден адрес на сървъра")
        }
        return url
    }

    private func authorize(_ req: inout URLRequest) {
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    func ping() async -> Bool {
        guard let url = try? makeURL("/v1/ping") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        do {
            let (data, resp) = try await Uploader.session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return obj["ok"] as? Bool == true
        } catch {
            return false
        }
    }

    func health() async -> ServerHealth {
        guard let url = try? makeURL("/v1/health") else { return .unreachable }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        authorize(&req)
        do {
            let (_, resp) = try await Uploader.session.data(for: req)
            switch (resp as? HTTPURLResponse)?.statusCode {
            case 200: return .ok
            case 401: return .unauthorized
            default: return .unreachable
            }
        } catch {
            return .unreachable
        }
    }

    func missing(files: [(name: String, size: Int)]) async throws -> [String] {
        var req = URLRequest(url: try makeURL("/v1/missing"))
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authorize(&req)
        var list: [[String: Any]] = []
        for f in files {
            list.append(["name": f.name, "size": f.size])
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: ["files": list])
        let (data, resp) = try await Uploader.session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw SyncFailure("/v1/missing: няма HTTP отговор")
        }
        if http.statusCode == 401 {
            throw ServerError.unauthorized
        }
        guard http.statusCode == 200 else {
            throw SyncFailure("/v1/missing върна HTTP \(http.statusCode)")
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let names = obj["missing"] as? [String] else {
            throw SyncFailure("/v1/missing: невалиден JSON")
        }
        return names
    }

    func upload(fileURL: URL, name: String, size: Int) async throws -> UploadResult {
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        var req = URLRequest(url: try makeURL("/v1/recordings/\(encoded)?size=\(size)"))
        req.httpMethod = "PUT"
        req.timeoutInterval = 120
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        authorize(&req)
        let (_, resp) = try await Uploader.session.upload(for: req, fromFile: fileURL)
        guard let http = resp as? HTTPURLResponse else {
            throw SyncFailure("Няма HTTP отговор")
        }
        switch http.statusCode {
        case 200: return .exists
        case 201: return .stored
        case 401: return .unauthorized
        case 409: return .conflict
        default: return .failed(http.statusCode)
        }
    }
}
