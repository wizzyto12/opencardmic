import XCTest
@testable import OpenCardMic

final class MemoryLogFiles: LogFiles {
    var data: [String: Data] = [:]
    func list() -> [String] { return Array(data.keys) }
    func size(_ name: String) -> Int? { return data[name]?.count }
    func append(_ d: Data, to name: String) throws { data[name, default: Data()].append(d) }
    func read(_ name: String, offset: Int, maxBytes: Int) -> Data {
        guard let d = data[name], offset < d.count else { return Data() }
        return Data(d[offset..<min(d.count, offset + maxBytes)])
    }
    func remove(_ name: String) { data[name] = nil }
    var total: Int { return data.values.reduce(0) { $0 + $1.count } }
}

final class PersistentLogTests: XCTestCase {
    private func make(_ fs: MemoryLogFiles, file: Int = 1024, files: Int = 3) -> PersistentLog {
        return PersistentLog(files: fs, maxFileBytes: file, maxFiles: files)
    }

    func testRotatesAndKeepsOnlyTheNewestFiles() {
        let fs = MemoryLogFiles()
        let log = make(fs)
        for i in 0..<100 { log.enqueue("line \(i) " + String(repeating: "x", count: 40)); log.flush() }
        XCTAssertEqual(fs.data.count, 3)
        XCTAssertTrue(fs.data.values.allSatisfy { $0.count <= 1024 })
        XCTAssertTrue(log.exportText().hasSuffix("line 99 " + String(repeating: "x", count: 40) + "\n"))
    }

    func testFloodNeverExceedsTheBound() {
        let fs = MemoryLogFiles()
        let log = make(fs, file: 2048, files: 4)
        for i in 0..<20000 { log.enqueue("flood \(i) " + String(repeating: "y", count: 100)) }
        log.flush()
        XCTAssertLessThanOrEqual(fs.total, 2048 * 4)
        XCTAssertLessThanOrEqual(fs.data.count, 4)
    }

    func testCursorWalksAcrossRetainedFilesInOrder() {
        let fs = MemoryLogFiles()
        let log = make(fs, file: 1024, files: 4)
        for i in 0..<30 { log.enqueue(String(format: "l%03d ", i) + String(repeating: "z", count: 100)) }
        log.flush()
        XCTAssertGreaterThan(fs.data.count, 1)
        var cursor: LogCursor?
        var seen: [String] = []
        while let c = log.readChunk(after: cursor, maxBytes: 600) {
            seen += c.text.split(separator: "\n").map { String($0.prefix(4)) }
            cursor = c.next
        }
        XCTAssertEqual(seen, (0..<30).map { String(format: "l%03d", $0) })
        XCTAssertNil(log.readChunk(after: cursor))
    }

    func testRotationBetweenUploadsFinishesOldFileThenNewOne() {
        let fs = MemoryLogFiles()
        let log = make(fs, file: 1024, files: 4)
        log.enqueue("a1"); log.enqueue("a2"); log.flush()
        let first = log.readChunk(after: nil)!
        XCTAssertEqual(first.text, "a1\na2\n")
        for i in 0..<20 { log.enqueue("b\(i) " + String(repeating: "q", count: 100)) }
        log.flush()
        var cursor: LogCursor? = first.next
        var all = ""
        while let c = log.readChunk(after: cursor) { all += c.text; cursor = c.next; XCTAssertFalse(c.dropped) }
        XCTAssertTrue(all.hasPrefix("b0 "))
        XCTAssertTrue(all.contains("b19 "))
        XCTAssertEqual(all.split(separator: "\n").count, 20)
    }

    func testRotatedAwayCursorIsReportedAsDropped() {
        let fs = MemoryLogFiles()
        let log = make(fs, file: 1024, files: 2)
        log.enqueue("old"); log.flush()
        let c = log.readChunk(after: nil)!
        for i in 0..<60 { log.enqueue("n\(i) " + String(repeating: "q", count: 100)); log.flush() }
        let next = log.readChunk(after: c.next)!
        XCTAssertTrue(next.dropped)
        XCTAssertFalse(next.text.contains("old"))
    }

    func testPartialLastLineIsTerminatedOnOpen() {
        let fs = MemoryLogFiles()
        fs.data[PersistentLog.name(1)] = Data("whole\npart".utf8)
        let log = make(fs)
        log.enqueue("after"); log.flush()
        XCTAssertEqual(log.tailLines(10), ["whole", "part", "after"])
        XCTAssertEqual(log.readChunk(after: nil)?.lines, 3)
    }

    func testCursorBeyondFileEndIsClamped() {
        let fs = MemoryLogFiles()
        let log = make(fs)
        log.enqueue("x"); log.flush()
        XCTAssertNil(log.readChunk(after: LogCursor(generation: 1, offset: 9999)))
        XCTAssertNotNil(log.readChunk(after: LogCursor(generation: 7, offset: 5)), "a newer-than-known generation restarts at the newest file")
    }

    func testPreloadTailReturnsLastLinesAcrossFilesWithoutPartialFirstLine() {
        let fs = MemoryLogFiles()
        let log = make(fs, file: 1024, files: 4)
        for i in 0..<50 { log.enqueue(String(format: "t%03d ", i) + String(repeating: "w", count: 60)) }
        log.flush()
        let tail = log.tailLines(20)
        XCTAssertEqual(tail.count, 20)
        XCTAssertEqual(tail.last?.prefix(4), "t049")
        XCTAssertEqual(tail.first?.prefix(4), "t030")
        let small = log.tailLines(400, maxBytes: 500)
        XCTAssertTrue(small.allSatisfy { $0.hasPrefix("t0") && $0.count > 60 }, "no cut-off first line")
    }

    func testRedactionBeforeWriteThroughTheBuffer() {
        let fs = MemoryLogFiles()
        let log = make(fs)
        var buffer = LogBuffer()
        let stored = buffer.append("10:00:00 Authorization: Bearer supersecretvalue123 token=abcdef123456")
        log.enqueue(stored.text); log.flush()
        let disk = log.exportText()
        XCTAssertFalse(disk.contains("supersecretvalue123"))
        XCTAssertFalse(disk.contains("abcdef123456"))
        XCTAssertTrue(disk.contains("[redacted]"))
    }

    func testEmbeddedNewlinesCannotForgeLines() {
        let fs = MemoryLogFiles()
        let log = make(fs)
        log.enqueue("one\ntwo"); log.flush()
        XCTAssertEqual(log.tailLines(10), ["one two"])
    }

    func testCursorEncoding() {
        XCTAssertEqual(LogCursor.decode(LogCursor(generation: 3, offset: 99).encoded), LogCursor(generation: 3, offset: 99))
        XCTAssertNil(LogCursor.decode("junk"))
        XCTAssertNil(LogCursor.decode(nil))
    }

    func testDirectoryBackedLogRoundTrips() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ocm-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = PersistentLog(files: DirectoryLogFiles(directory: dir), maxFileBytes: 1024, maxFiles: 2)
        for i in 0..<40 { log.enqueue("d\(i) " + String(repeating: "k", count: 80)) }
        log.flush()
        let reopened = PersistentLog(files: DirectoryLogFiles(directory: dir), maxFileBytes: 1024, maxFiles: 2)
        XCTAssertTrue(reopened.tailLines(1).first?.hasPrefix("d39 ") == true)
        XCTAssertLessThanOrEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 2)
    }
}

@MainActor
final class LogShipperFileTests: XCTestCase {
    private let cfg = ServerConfig(url: "https://a.example", token: "token-a-123456", name: "A")

    func testShipsFromFilesAndPersistsTheCursor() async {
        let fs = MemoryLogFiles()
        let log = PersistentLog(files: fs, maxFileBytes: 1024, maxFiles: 4)
        for i in 0..<20 { log.enqueue("10:00:00 e\(i) " + String(repeating: "x", count: 100)) }
        log.flush()
        var saved: LogCursor?
        var sent = ""
        let s = LogShipper()
        s.config = { self.cfg }
        s.fileChunk = { c, m in log.readChunk(after: c, maxBytes: m) }
        s.saveCursor = { saved = $0 }
        s.send = { t, _ in sent += t }
        s.setEnabled(false)
        _ = await s.sendNow()
        XCTAssertEqual(sent.split(separator: "\n").count, 20)
        XCTAssertNotNil(saved)
        // A second shipper resumes from the persisted cursor: only new lines go out.
        log.enqueue("10:00:01 fresh"); log.flush()
        var again = ""
        let s2 = LogShipper()
        s2.config = { self.cfg }
        s2.fileChunk = { c, m in log.readChunk(after: c, maxBytes: m) }
        s2.loadCursor = { saved }
        s2.send = { t, _ in again += t }
        _ = await s2.sendNow()
        XCTAssertEqual(again, "10:00:01 fresh\n")
    }
}
