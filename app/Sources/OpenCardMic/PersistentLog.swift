import Foundation

/// The few file operations the persistent log needs, so rotation, cursors and preload run against memory in tests.
protocol LogFiles: AnyObject {
    func list() -> [String]
    func size(_ name: String) -> Int?
    func append(_ data: Data, to name: String) throws
    func read(_ name: String, offset: Int, maxBytes: Int) -> Data
    func remove(_ name: String)
}

/// A position in the rotating log: which file generation and the byte offset inside it.
struct LogCursor: Equatable, Codable {
    var generation: Int
    var offset: Int

    var encoded: String { return "\(generation):\(offset)" }

    static func decode(_ text: String?) -> LogCursor? {
        guard let text = text else { return nil }
        let parts = text.split(separator: ":")
        guard parts.count == 2, let g = Int(parts[0]), let o = Int(parts[1]), g >= 0, o >= 0 else { return nil }
        return LogCursor(generation: g, offset: o)
    }
}

struct LogChunk: Equatable {
    var text: String
    var lines: Int
    var next: LogCursor
    /// Older lines were rotated away before they could be sent.
    var dropped: Bool
}

/// Rotating on-disk log: `log-<generation>.log`, each at most `maxFileBytes`, the newest `maxFiles` kept, so the total
/// never exceeds `maxFileBytes * maxFiles`. Lines arrive already redacted. `enqueue` is cheap and thread-safe; `flush`
/// does the IO (call it off the main thread) and is also the only writer, so a reader after `flush` sees everything.
final class PersistentLog {
    static let defaultFileBytes = 5 * 1024 * 1024
    static let defaultFiles = 4

    private let files: LogFiles
    let maxFileBytes: Int
    let maxFiles: Int
    private let pendingLock = NSLock()
    private let ioLock = NSLock()
    private var pending: [String] = []
    private var currentGen = 0
    private var currentSize = 0

    init(files: LogFiles, maxFileBytes: Int = PersistentLog.defaultFileBytes, maxFiles: Int = PersistentLog.defaultFiles) {
        self.files = files
        self.maxFileBytes = max(1024, maxFileBytes)
        self.maxFiles = max(1, maxFiles)
        recover()
    }

    static func name(_ gen: Int) -> String { return String(format: "log-%08d.log", gen) }

    static func generation(of name: String) -> Int? {
        guard name.hasPrefix("log-"), name.hasSuffix(".log") else { return nil }
        return Int(name.dropFirst(4).dropLast(4))
    }

    private func generations() -> [Int] {
        return files.list().compactMap { PersistentLog.generation(of: $0) }.sorted()
    }

    /// After a kill the last line may be cut short: end it so the next line starts clean. Drops files beyond the limit.
    private func recover() {
        let gens = generations()
        guard let newest = gens.last else { currentGen = 0; currentSize = 0; return }
        currentGen = newest
        currentSize = files.size(PersistentLog.name(newest)) ?? 0
        if currentSize > 0 {
            let last = files.read(PersistentLog.name(newest), offset: currentSize - 1, maxBytes: 1)
            if last.first != 0x0A {
                try? files.append(Data([0x0A]), to: PersistentLog.name(newest))
                currentSize += 1
            }
        }
        for g in gens where g <= newest - maxFiles { files.remove(PersistentLog.name(g)) }
    }

    func enqueue(_ line: String) {
        pendingLock.lock()
        pending.append(line)
        pendingLock.unlock()
    }

    var hasPending: Bool {
        pendingLock.lock(); defer { pendingLock.unlock() }
        return !pending.isEmpty
    }

    /// Writes everything queued. Never throws: a failing disk must not break the app, the lines are dropped.
    func flush() {
        pendingLock.lock()
        let lines = pending
        pending = []
        pendingLock.unlock()
        guard !lines.isEmpty else { return }
        ioLock.lock()
        defer { ioLock.unlock() }
        var acc = Data()
        func commit() {
            guard !acc.isEmpty else { return }
            if currentGen == 0 { currentGen = 1 }
            do {
                try files.append(acc, to: PersistentLog.name(currentGen))
                currentSize += acc.count
            } catch {}
            acc = Data()
        }
        for line in lines {
            let bytes = Data((line.replacingOccurrences(of: "\n", with: " ") + "\n").utf8)
            if currentSize + acc.count > 0 && currentSize + acc.count + bytes.count > maxFileBytes {
                commit()
                currentGen += 1
                currentSize = 0
                for g in generations() where g <= currentGen - maxFiles { files.remove(PersistentLog.name(g)) }
            }
            acc.append(bytes)
        }
        commit()
    }

    // MARK: Reading

    /// The most recent `count` lines (at most `maxBytes` read), oldest first, read from the tail of the newest files.
    func tailLines(_ count: Int, maxBytes: Int = 256 * 1024) -> [String] {
        ioLock.lock(); defer { ioLock.unlock() }
        var result: [String] = []
        var budget = maxBytes
        for g in generations().reversed() {
            guard result.count < count, budget > 0 else { break }
            let name = PersistentLog.name(g)
            let size = files.size(name) ?? 0
            if size == 0 { continue }
            let start = max(0, size - budget)
            let data = files.read(name, offset: start, maxBytes: size - start)
            budget -= data.count
            var lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            if start > 0 && !lines.isEmpty { lines.removeFirst() }
            result = lines + result
        }
        return Array(result.suffix(count))
    }

    /// The most recent log text, at most `maxBytes`, starting on a line boundary.
    func exportText(maxBytes: Int = 5 * 1024 * 1024) -> String {
        ioLock.lock(); defer { ioLock.unlock() }
        var parts: [Data] = []
        var budget = maxBytes
        for g in generations().reversed() where budget > 0 {
            let name = PersistentLog.name(g)
            let size = files.size(name) ?? 0
            if size == 0 { continue }
            let start = max(0, size - budget)
            var data = files.read(name, offset: start, maxBytes: size - start)
            budget -= data.count
            if start > 0, let nl = data.firstIndex(of: 0x0A) { data = data.subdata(in: data.index(after: nl)..<data.endIndex) }
            parts.insert(data, at: 0)
        }
        return String(decoding: parts.reduce(Data(), +), as: UTF8.self)
    }

    /// The next block of complete lines after `cursor`, walking across the retained files in order. nil when caught up.
    func readChunk(after cursor: LogCursor?, maxBytes: Int = LogShipping.maxBatchBytes) -> LogChunk? {
        ioLock.lock(); defer { ioLock.unlock() }
        let gens = generations()
        guard let oldest = gens.first, let newest = gens.last else { return nil }
        var gen: Int
        var offset: Int
        var dropped = false
        if let c = cursor {
            if c.generation > newest {
                gen = newest; offset = 0
            } else if let g = gens.first(where: { $0 >= c.generation }) {
                gen = g
                offset = g == c.generation ? c.offset : 0
                dropped = g != c.generation
            } else {
                return nil
            }
        } else {
            gen = oldest; offset = 0
        }
        while true {
            let name = PersistentLog.name(gen)
            let size = files.size(name) ?? 0
            if offset > size { offset = size }
            if offset < size {
                var data = files.read(name, offset: offset, maxBytes: min(maxBytes, size - offset))
                if offset + data.count < size, let nl = data.lastIndex(of: 0x0A) { data = data.subdata(in: data.startIndex..<data.index(after: nl)) }
                guard !data.isEmpty else { return nil }
                let text = String(decoding: data, as: UTF8.self)
                let lines = text.reduce(0) { $0 + ($1 == "\n" ? 1 : 0) } + (text.hasSuffix("\n") ? 0 : 1)
                return LogChunk(text: text.hasSuffix("\n") ? text : text + "\n", lines: lines,
                                next: LogCursor(generation: gen, offset: offset + data.count), dropped: dropped)
            }
            guard let nextGen = gens.first(where: { $0 > gen }) else { return nil }
            gen = nextGen
            offset = 0
        }
    }
}

/// Real directory in Application Support: excluded from backup, readable after the first unlock so background wakes
/// can still write.
final class DirectoryLogFiles: LogFiles {
    let directory: URL
    private let fm = FileManager.default

    init(directory: URL) {
        self.directory = directory
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private func url(_ name: String) -> URL { return directory.appendingPathComponent(name) }

    func list() -> [String] { return (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] }

    func size(_ name: String) -> Int? {
        guard let attrs = try? fm.attributesOfItem(atPath: url(name).path), let n = attrs[.size] as? NSNumber else { return nil }
        return n.intValue
    }

    func append(_ data: Data, to name: String) throws {
        let path = url(name).path
        if !fm.fileExists(atPath: path) {
            #if os(iOS)
            let attrs: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            #else
            let attrs: [FileAttributeKey: Any]? = nil
            #endif
            fm.createFile(atPath: path, contents: nil, attributes: attrs)
        }
        let handle = try FileHandle(forWritingTo: url(name))
        defer { try? handle.close() }
        _ = try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    func read(_ name: String, offset: Int, maxBytes: Int) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url(name)) else { return Data() }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(offset))
            return try handle.read(upToCount: maxBytes) ?? Data()
        } catch { return Data() }
    }

    func remove(_ name: String) { try? fm.removeItem(at: url(name)) }
}
