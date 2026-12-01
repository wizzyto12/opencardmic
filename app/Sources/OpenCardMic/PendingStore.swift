import Foundation

struct PendingFile: Equatable {
    let id: RecordingID
    let url: URL
    let size: Int
    let version: Int
}

/// One committed pending file handed to the uploader. Immutable: completion is matched against the exact
/// (identity, version), never just a path.
struct UploadJob: Equatable {
    let id: RecordingID
    let url: URL
    let size: Int
    let version: Int
}

/// In-memory view of the committed pending files plus which of them have an upload in flight.
struct PendingInventory {
    private var files: [RecordingID: PendingFile] = [:]
    private var active: [RecordingID: UploadJob] = [:]
    private var nextVersion = 1

    var count: Int { return files.count }
    var all: [PendingFile] { return files.values.sorted { $0.id < $1.id } }

    func file(_ id: RecordingID) -> PendingFile? { return files[id] }
    func isActive(_ id: RecordingID) -> Bool { return active[id] != nil }

    mutating func load(_ list: [(id: RecordingID, url: URL, size: Int)]) {
        files = [:]
        for item in list {
            files[item.id] = PendingFile(id: item.id, url: item.url, size: item.size, version: nextVersion)
            nextVersion += 1
        }
    }

    /// Registers a freshly committed file. Returns nil (and changes nothing) while that recording is
    /// uploading, so an active upload source is never replaced.
    @discardableResult
    mutating func commit(id: RecordingID, url: URL, size: Int) -> PendingFile? {
        if active[id] != nil { return nil }
        let f = PendingFile(id: id, url: url, size: size, version: nextVersion)
        nextVersion += 1
        files[id] = f
        return f
    }

    mutating func begin(_ id: RecordingID) -> UploadJob? {
        guard active[id] == nil, let f = files[id] else { return nil }
        let job = UploadJob(id: id, url: f.url, size: f.size, version: f.version)
        active[id] = job
        return job
    }

    /// Ends the job without deleting anything (cancel, failure, conflict, malformed response).
    mutating func abandon(_ job: UploadJob) {
        if active[job.id] == job { active[job.id] = nil }
    }

    /// Ends the job after a valid acknowledgement. True only when the pending entry is still exactly the
    /// acknowledged job, i.e. the file may be deleted.
    mutating func complete(_ job: UploadJob) -> Bool {
        guard active[job.id] == job else { return false }
        active[job.id] = nil
        guard let f = files[job.id], f.version == job.version, f.url == job.url, f.size == job.size else {
            return false
        }
        files[job.id] = nil
        return true
    }
}

struct ScannedFile: Sendable {
    let serial: String
    let name: String
    let url: URL
    let size: Int
}

/// All pending-directory I/O (enumeration, stat, delete) runs on one serial queue, off the main actor.
final class StorageWorker: @unchecked Sendable {
    static let legacySerial = "legacy"

    let baseDir: URL
    private let queue = DispatchQueue(label: "opencardmic.storage")

    init(baseDir: URL) {
        self.baseDir = baseDir
    }

    func scan(removeStaleParts: Bool) async -> (files: [ScannedFile], ignored: Int) {
        return await withCheckedContinuation { c in
            queue.async { [baseDir] in
                c.resume(returning: StorageWorker.scanSync(baseDir: baseDir, removeStaleParts: removeStaleParts))
            }
        }
    }

    func remove(_ url: URL) async -> Error? {
        return await withCheckedContinuation { c in
            queue.async {
                do {
                    try FileManager.default.removeItem(at: url)
                    c.resume(returning: nil)
                } catch {
                    let missing = (error as NSError).code == NSFileNoSuchFileError
                        || (error as NSError).code == NSFileReadNoSuchFileError
                    c.resume(returning: missing ? nil : error)
                }
            }
        }
    }

    /// Atomically-enough replaces `dest` with the finished `.part` (same directory, same volume).
    func replace(_ dest: URL, with part: URL) async -> Error? {
        return await withCheckedContinuation { c in
            queue.async {
                let fm = FileManager.default
                do {
                    if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                    try fm.moveItem(at: part, to: dest)
                    c.resume(returning: nil)
                } catch {
                    c.resume(returning: error)
                }
            }
        }
    }

    /// SHA-256 of the file, computed on the storage queue (never on the main actor).
    func sha256(of url: URL) async -> String? {
        return await withCheckedContinuation { c in
            queue.async {
                c.resume(returning: SHA256Hasher.hexDigest(ofFile: url))
            }
        }
    }

    func size(of url: URL) async -> Int? {
        return await withCheckedContinuation { c in
            queue.async {
                c.resume(returning: StorageWorker.fileSize(url))
            }
        }
    }

    static func fileSize(_ url: URL) -> Int? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let n = attrs[.size] as? NSNumber else { return nil }
        return n.intValue
    }

    static func scanSync(baseDir: URL, removeStaleParts: Bool) -> (files: [ScannedFile], ignored: Int) {
        let fm = FileManager.default
        try? fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
        var result: [ScannedFile] = []
        var ignored = 0
        let top = (try? fm.contentsOfDirectory(at: baseDir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        func consider(_ u: URL, serial: String) {
            let name = u.lastPathComponent
            if name.hasSuffix(".part") {
                if removeStaleParts { try? fm.removeItem(at: u) }
                return
            }
            guard RecordingFilename.isValid(name) else {
                if name.hasSuffix(".asr") { ignored += 1 }
                return
            }
            guard let size = fileSize(u), size > 0 else { return }
            result.append(ScannedFile(serial: serial, name: name, url: u, size: size))
        }
        for u in top {
            let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            if isDir {
                let serial = u.lastPathComponent
                guard CardMatcher.normalizeSerial(serial) == serial else {
                    ignored += 1
                    continue
                }
                let inner = (try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)) ?? []
                for f in inner { consider(f, serial: serial) }
            } else {
                consider(u, serial: legacySerial)
            }
        }
        return (result, ignored)
    }
}
