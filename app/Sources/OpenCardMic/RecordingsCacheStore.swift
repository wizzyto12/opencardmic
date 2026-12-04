import Foundation

final class RecordingsCacheStore {
    private enum Op {
        case write(() -> Data?)
        case remove
    }

    private let dir: URL
    private let queue = DispatchQueue(label: "opencardmic.recordings-cache", qos: .utility)
    private let lock = NSLock()
    private var pending: [String: Op] = [:]
    private(set) var encodeCount = 0

    init(dir: URL? = nil) {
        if let dir = dir {
            self.dir = dir
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.dir = base.appendingPathComponent("OpenCardMic", isDirectory: true)
                .appendingPathComponent("recordings", isDirectory: true)
        }
    }

    func load<T: Decodable>(_ type: T.Type, file: String) -> T? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(file)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// Takes a value-type snapshot now, encodes and writes on the serial queue. A newer save or remove of the same
    /// file replaces one still waiting, so a burst encodes and writes only the last value.
    func save<T: Encodable>(_ value: T, file: String) {
        enqueue(file, .write({ [weak self] in
            self?.bumpEncodeCount()
            return try? JSONEncoder().encode(value)
        }))
    }

    func remove(file: String) {
        enqueue(file, .remove)
    }

    /// Blocks until everything queued so far has been written. For tests.
    func waitUntilIdle() {
        queue.sync {}
    }

    private func bumpEncodeCount() {
        lock.lock(); encodeCount += 1; lock.unlock()
    }

    private func enqueue(_ file: String, _ op: Op) {
        lock.lock()
        pending[file] = op
        lock.unlock()
        let dir = self.dir
        queue.async { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let op = self.pending.removeValue(forKey: file)
            self.lock.unlock()
            guard let op = op else { return }
            let url = dir.appendingPathComponent(file)
            switch op {
            case .write(let encode):
                guard let data = encode() else { return }
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
            case .remove:
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
