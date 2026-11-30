import Foundation

enum UploadResult {
    case stored
    case exists
    case conflict
    case failed(Int)
}

struct Uploader {
    let base: String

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

    func health() async -> Bool {
        guard let url = try? makeURL("/health") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        do {
            let (_, resp) = try await Uploader.session.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    func missing(files: [(name: String, size: Int)]) async throws -> [String] {
        var req = URLRequest(url: try makeURL("/missing"))
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var list: [[String: Any]] = []
        for f in files {
            list.append(["name": f.name, "size": f.size])
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: ["files": list])
        let (data, resp) = try await Uploader.session.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw SyncFailure("/missing върна неочакван отговор")
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let names = obj["missing"] as? [String] else {
            throw SyncFailure("/missing: невалиден JSON")
        }
        return names
    }

    func upload(fileURL: URL, name: String, size: Int) async throws -> UploadResult {
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        var req = URLRequest(url: try makeURL("/upload/\(encoded)?size=\(size)"))
        req.httpMethod = "PUT"
        req.timeoutInterval = 120
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (_, resp) = try await Uploader.session.upload(for: req, fromFile: fileURL)
        guard let http = resp as? HTTPURLResponse else {
            throw SyncFailure("Няма HTTP отговор")
        }
        switch http.statusCode {
        case 200: return .exists
        case 201: return .stored
        case 409: return .conflict
        default: return .failed(http.statusCode)
        }
    }
}
