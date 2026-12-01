import XCTest
@testable import OpenCardMic

final class TransferWriterTests: XCTestCase {
    private func tempURL(_ name: String = "20261201_140500.asr.part") -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("occ-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name)
    }

    func testOrderedBatchedWritesAndFinalFlush() async throws {
        let url = tempURL()
        let w = try TransferWriter(url: url, maxBytes: 1_000_000, limits: .init(batchBytes: 64, maxQueuedBytes: 1_000_000))
        var expected = Data()
        for i in 0..<500 {
            let chunk = Data((0..<20).map { UInt8((i &+ $0) & 0xFF) })
            expected.append(chunk)
            w.append(chunk)
        }
        let n = try await w.finish()
        XCTAssertEqual(n, expected.count)
        XCTAssertEqual(try Data(contentsOf: url), expected)
    }

    func testExcessBytesFailTheTransfer() async throws {
        let url = tempURL()
        let w = try TransferWriter(url: url, maxBytes: 10)
        w.append(Data(count: 6))
        w.append(Data(count: 6))
        do {
            _ = try await w.finish()
            XCTFail("expected failure")
        } catch let e as WriterFailure {
            if case .exceeded = e {} else { XCTFail("wrong failure \(e)") }
        }
    }

    func testBacklogFailsInsteadOfDroppingSilently() async throws {
        let url = tempURL()
        let gate = DispatchSemaphore(value: 0)
        let w = try TransferWriter(url: url, maxBytes: 1000,
                                   limits: .init(batchBytes: 4, maxQueuedBytes: 8), writeGate: gate)
        for _ in 0..<4 { w.append(Data(count: 4)) }
        for _ in 0..<8 { gate.signal() }
        do {
            _ = try await w.finish()
            XCTFail("expected backlog failure")
        } catch let e as WriterFailure {
            if case .backlog = e {} else { XCTFail("wrong failure \(e)") }
        }
    }

    func testWriteFailureSurfacesOnFinish() async throws {
        guard let h = FileHandle(forWritingAtPath: "/dev/full") else { throw XCTSkip("no /dev/full") }
        let w = TransferWriter(handle: h, url: tempURL(), maxBytes: 1_000_000, limits: .init(batchBytes: 8, maxQueuedBytes: 1_000_000))
        w.append(Data(count: 64))
        do {
            _ = try await w.finish()
            XCTFail("expected write failure")
        } catch let e as WriterFailure {
            if case .io = e {} else { XCTFail("wrong failure \(e)") }
        }
    }

    func testAbortRemovesOnlyThePartAndIsIdempotent() async throws {
        let url = tempURL()
        let keep = url.deletingLastPathComponent().appendingPathComponent("20261201_140000.asr")
        try Data([1, 2, 3]).write(to: keep)
        let w = try TransferWriter(url: url, maxBytes: 100)
        w.append(Data(count: 10))
        await w.abort()
        await w.abort()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keep.path))
    }

    func testShortTransferReportsActualCount() async throws {
        let w = try TransferWriter(url: tempURL(), maxBytes: 100)
        w.append(Data(count: 30))
        let n = try await w.finish()
        XCTAssertEqual(n, 30)
    }
}

final class IdentityAndInventoryTests: XCTestCase {
    private func id(_ serial: String, _ name: String = "20261201_140500.asr") -> RecordingID {
        return RecordingID(cardSerial: serial, name: name)
    }

    private func url(_ s: String) -> URL { return URL(fileURLWithPath: "/tmp/\(s)") }

    func testSameFilenameOnTwoCardsIsTwoIdentities() {
        var inv = PendingInventory()
        inv.commit(id: id("A"), url: url("A/x"), size: 10)
        inv.commit(id: id("B"), url: url("B/x"), size: 10)
        XCTAssertEqual(inv.count, 2)
        XCTAssertNotEqual(id("A"), id("B"))
        let rows = [RecordingRow(cardSerial: "A", name: "n", date: nil, durationS: 1, size: 1, state: .waiting),
                    RecordingRow(cardSerial: "B", name: "n", date: nil, durationS: 1, size: 1, state: .waiting)]
        XCTAssertEqual(Set(rows.map { $0.id }).count, 2)
    }

    func testReplacementIsDeferredWhileUploadIsActive() {
        var inv = PendingInventory()
        inv.commit(id: id("A"), url: url("A/x"), size: 10)
        let job = inv.begin(id("A"))
        XCTAssertNotNil(job)
        XCTAssertNil(inv.begin(id("A")))
        XCTAssertNil(inv.commit(id: id("A"), url: url("A/x"), size: 99))
        XCTAssertEqual(inv.file(id("A"))?.size, 10)
        XCTAssertTrue(inv.complete(job!))
        XCTAssertEqual(inv.count, 0)
    }

    func testOldAcknowledgementCannotDeleteReplacementJob() {
        var inv = PendingInventory()
        inv.commit(id: id("A"), url: url("A/x"), size: 10)
        let old = inv.begin(id("A"))!
        inv.abandon(old)
        inv.commit(id: id("A"), url: url("A/x"), size: 20)
        let fresh = inv.begin(id("A"))!
        XCTAssertFalse(inv.complete(old))
        XCTAssertEqual(inv.file(id("A"))?.size, 20)
        XCTAssertTrue(inv.complete(fresh))
    }

    func testAcknowledgementForReplacedVersionKeepsNewFile() {
        var inv = PendingInventory()
        inv.commit(id: id("A"), url: url("A/x"), size: 10)
        let job = inv.begin(id("A"))!
        inv.abandon(job)
        inv.commit(id: id("A"), url: url("A/x"), size: 20)
        XCTAssertFalse(inv.complete(job))
        XCTAssertEqual(inv.count, 1)
    }

    func testAbandonedJobKeepsFile() {
        var inv = PendingInventory()
        inv.commit(id: id("A"), url: url("A/x"), size: 10)
        let job = inv.begin(id("A"))!
        inv.abandon(job)
        XCTAssertEqual(inv.count, 1)
        XCTAssertFalse(inv.isActive(id("A")))
        XCTAssertNotNil(inv.begin(id("A")))
    }

    func testScanKeepsCompleteFilesIgnoresPartsAndBadNames() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("occ-scan-\(UUID().uuidString)")
        let dir = base.appendingPathComponent("SN1", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: dir.appendingPathComponent("20261201_140500.asr"))
        try Data([1, 2]).write(to: dir.appendingPathComponent("20261201_140600.asr.part"))
        try Data([1]).write(to: dir.appendingPathComponent("evil name.asr"))
        try Data([1]).write(to: base.appendingPathComponent("20261201_140700.asr"))
        let worker = StorageWorker(baseDir: base)
        let scan = await worker.scan(removeStaleParts: true)
        let names = Set(scan.files.map { "\($0.serial)/\($0.name)" })
        XCTAssertEqual(names, ["SN1/20261201_140500.asr", "legacy/20261201_140700.asr"])
        XCTAssertEqual(scan.ignored, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("20261201_140600.asr.part").path))
        let err = await worker.remove(dir.appendingPathComponent("20261201_140500.asr"))
        XCTAssertNil(err)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("20261201_140500.asr").path))
    }
}

final class ReceiptTests: XCTestCase {
    func testReceiptsAreScopedByServerCardNameAndSize() {
        var r = ReceiptStore()
        r.add(server: "id:S1", serial: "A", name: "n.asr", size: 10)
        XCTAssertTrue(r.contains(servers: ["id:S1"], serial: "A", name: "n.asr", size: 10))
        XCTAssertFalse(r.contains(servers: ["id:S2"], serial: "A", name: "n.asr", size: 10))
        XCTAssertFalse(r.contains(servers: ["id:S1"], serial: "B", name: "n.asr", size: 10))
        XCTAssertFalse(r.contains(servers: ["id:S1"], serial: "A", name: "n.asr", size: 11))
        XCTAssertTrue(r.contains(servers: ["url:x", "id:S1"], serial: "A", name: "n.asr", size: 10))
    }

    func testLegacyNameOnlyReceiptsMigrateForTheCurrentServerOnly() {
        var r = ReceiptStore()
        r.migrateLegacy(names: ["20261201_140500.asr", "../evil"], server: "url:a", serial: "A")
        XCTAssertTrue(r.contains(servers: ["url:a"], serial: "A", name: "20261201_140500.asr", size: 123))
        XCTAssertFalse(r.contains(servers: ["url:b"], serial: "A", name: "20261201_140500.asr", size: 123))
        XCTAssertEqual(r.entries.count, 1)
    }

    func testCapDropsOldestAndKeepsCounts() {
        var r = ReceiptStore()
        for i in 0..<(ReceiptStore.maxEntries + 50) {
            r.add(server: "s", serial: "A", name: "n\(i)", size: 1)
        }
        XCTAssertEqual(r.entries.count, ReceiptStore.maxEntries)
        XCTAssertFalse(r.contains(servers: ["s"], serial: "A", name: "n0", size: 1))
        XCTAssertTrue(r.contains(servers: ["s"], serial: "A", name: "n\(ReceiptStore.maxEntries + 49)", size: 1))
    }

    func testServerKeysPreferIdAndFallBackToUrl() {
        XCTAssertEqual(ServerKey.keys(url: "https://Host.example/", serverID: "abc"), ["id:abc", "url:https://host.example"])
        XCTAssertEqual(ServerKey.keys(url: "http://h:1", serverID: nil), ["url:http://h:1"])
    }
}

final class ValidationTests: XCTestCase {
    func testFilenameGrammar() {
        XCTAssertTrue(RecordingFilename.isValid("20261201_140500.asr"))
        for bad in ["../20261201_140500.asr", "20261201_140500.asr/..", "20261201_140500.ogg", "2026120_1140500.asr",
                    "20261201_140500.asr\u{0}", "２０２６１２０１_１４０５００.asr", "", "a/b", "20261201_140500.ASR"] {
            XCTAssertFalse(RecordingFilename.isValid(bad), bad)
        }
    }

    func testPathContainment() {
        let base = URL(fileURLWithPath: "/data/pending")
        XCTAssertNotNil(PathSafety.pendingFile(base: base, serial: "SN-1", name: "20261201_140500.asr"))
        XCTAssertNil(PathSafety.pendingFile(base: base, serial: "..", name: "20261201_140500.asr"))
        XCTAssertNil(PathSafety.pendingFile(base: base, serial: "a/b", name: "20261201_140500.asr"))
        XCTAssertNil(PathSafety.pendingFile(base: base, serial: "SN1", name: "../../x.asr"))
        XCTAssertFalse(PathSafety.isContained(URL(fileURLWithPath: "/data/pending/../secret"), in: base))
        XCTAssertFalse(PathSafety.isContained(URL(fileURLWithPath: "/data/pending-evil/x"), in: base))
    }

    func testSizeBounds() {
        XCTAssertFalse(SizeBounds.isValid(0))
        XCTAssertFalse(SizeBounds.isValid(-1))
        XCTAssertTrue(SizeBounds.isValid(1))
        XCTAssertTrue(SizeBounds.isValid(SizeBounds.maxRecordingBytes))
        XCTAssertFalse(SizeBounds.isValid(SizeBounds.maxRecordingBytes + 1))
    }

    func testSetupURLsWithUserinfoQueryFragmentAreRejected() {
        for bad in ["https://user:pw@example.com", "https://example.com?x=1", "https://example.com/#frag", "https://u@example.com"] {
            if case .failure(let e) = SetupURI.makeConfig(url: bad, token: "t", name: "") {
                XCTAssertEqual(e, .unsafeURL, bad)
            } else {
                XCTFail("accepted \(bad)")
            }
        }
        if case .failure = SetupURI.makeConfig(url: "http://100.64.0.10:8791/base/", token: "t", name: "") {
            XCTFail("plain http on a VPN address must keep working")
        }
    }

    func testEndpointIsBuiltStructurally() {
        let u = ServerEndpoint.url(base: "https://h.example:8443/base/", segments: ["v1", "recordings", "20261201_140500.asr"],
                                   query: [("size", "12")])
        XCTAssertEqual(u?.absoluteString, "https://h.example:8443/base/v1/recordings/20261201_140500.asr?size=12")
        let odd = ServerEndpoint.url(base: "http://h", segments: ["v1", "a/b?c#d"])
        XCTAssertEqual(odd?.absoluteString, "http://h/v1/a%2Fb%3Fc%23d")
    }

    func testRecordingDatesUseGregorianCalendar() {
        XCTAssertEqual(RecordingName.deviceCalendar.identifier, .gregorian)
        let d = RecordingName.date(from: "20261201_140500.asr")
        XCTAssertNotNil(d)
        if let d = d {
            let c = RecordingName.deviceCalendar.dateComponents([.year, .month, .day], from: d)
            XCTAssertEqual(c.year, 2026)
            XCTAssertEqual(c.month, 12)
            XCTAssertEqual(c.day, 1)
        }
    }
}

final class ResponseValidationTests: XCTestCase {
    private func json(_ s: String) -> Data { return Data(s.utf8) }

    func testUploadAcknowledgementsMustCarryTheDocumentedStatus() {
        XCTAssertEqual(ResponseValidator.upload(status: 200, body: json("{\"status\":\"exists\"}")), .exists)
        XCTAssertEqual(ResponseValidator.upload(status: 201, body: json("{\"status\":\"stored\",\"ogg\":false}")), .stored)
        XCTAssertEqual(ResponseValidator.upload(status: 200, body: json("<html>login</html>")), .malformed)
        XCTAssertEqual(ResponseValidator.upload(status: 200, body: json("{\"status\":\"stored\"}")), .malformed)
        XCTAssertEqual(ResponseValidator.upload(status: 201, body: json("{}")), .malformed)
        XCTAssertEqual(ResponseValidator.upload(status: 200, body: Data()), .malformed)
    }

    func testStatusMapping() {
        XCTAssertEqual(ResponseValidator.upload(status: 401, body: Data()), .unauthorized)
        XCTAssertEqual(ResponseValidator.upload(status: 403, body: Data()), .forbidden)
        XCTAssertEqual(ResponseValidator.upload(status: 409, body: Data()), .conflict)
        XCTAssertEqual(ResponseValidator.upload(status: 413, body: Data()), .tooLarge)
        XCTAssertEqual(ResponseValidator.upload(status: 503, body: Data()), .serverError(503))
        XCTAssertEqual(ResponseValidator.upload(status: 302, body: Data()), .failed(302))
        XCTAssertNotNil(ResponseValidator.message(for: .conflict))
        XCTAssertNotNil(ResponseValidator.message(for: .malformed))
        XCTAssertNil(ResponseValidator.message(for: .stored))
    }

    func testPingAndHealthValidateIdentity() {
        XCTAssertTrue(ResponseValidator.ping(status: 200, body: json("{\"ok\":true,\"app\":\"opencardmic\",\"api\":1}")))
        XCTAssertFalse(ResponseValidator.ping(status: 200, body: json("{\"ok\":true}")))
        XCTAssertFalse(ResponseValidator.ping(status: 200, body: json("{\"ok\":true,\"app\":\"other\",\"api\":1}")))
        XCTAssertFalse(ResponseValidator.ping(status: 200, body: json("<html/>")))
        XCTAssertEqual(ResponseValidator.health(status: 200, body: json("{\"ok\":true,\"api\":1,\"server_id\":\"abc\"}")),
                       .ok(serverID: "abc"))
        XCTAssertEqual(ResponseValidator.health(status: 200, body: json("<html/>")), .unreachable)
        XCTAssertEqual(ResponseValidator.health(status: 401, body: Data()), .unauthorized)
        XCTAssertEqual(ResponseValidator.health(status: 502, body: Data()), .unreachable)
    }

    func testMissingOnlyReturnsRequestedNames() throws {
        let names = try ResponseValidator.missing(status: 200,
                                                  body: json("{\"missing\":[\"a.asr\",\"../evil\"]}"),
                                                  requested: ["a.asr", "b.asr"])
        XCTAssertEqual(names, ["a.asr"])
        XCTAssertThrowsError(try ResponseValidator.missing(status: 401, body: Data(), requested: []))
        XCTAssertThrowsError(try ResponseValidator.missing(status: 200, body: json("nope"), requested: []))
        XCTAssertThrowsError(try ResponseValidator.missing(status: 500, body: Data(), requested: []))
    }

    func testRedirectsStayOnTheSameOrigin() {
        let a = URL(string: "http://h.example/v1/ping")!
        XCTAssertTrue(RedirectPolicy.allows(from: a, to: URL(string: "https://h.example/v1/ping")!))
        XCTAssertTrue(RedirectPolicy.allows(from: a, to: URL(string: "http://h.example/v1/other")!))
        XCTAssertFalse(RedirectPolicy.allows(from: a, to: URL(string: "https://evil.example/v1/ping")!))
        XCTAssertFalse(RedirectPolicy.allows(from: URL(string: "https://h.example/x")!, to: URL(string: "http://h.example/x")!))
        XCTAssertFalse(RedirectPolicy.allows(from: URL(string: "http://h.example:8791/x")!, to: URL(string: "http://h.example:9/x")!))
    }
}

final class LogBufferTests: XCTestCase {
    func testCountCapAndStableIncreasingIds() {
        var b = LogBuffer(maxEntries: 5, maxLineBytes: 100, maxTotalBytes: 10_000)
        for i in 0..<12 { b.append("line \(i)") }
        XCTAssertEqual(b.entries.count, 5)
        XCTAssertEqual(b.entries.map { $0.id }, [8, 9, 10, 11, 12])
        XCTAssertEqual(b.entries.first?.text, "line 7")
    }

    func testByteCapAndLineCap() {
        var b = LogBuffer(maxEntries: 400, maxLineBytes: 20, maxTotalBytes: 100)
        for _ in 0..<50 { b.append(String(repeating: "x", count: 500)) }
        XCTAssertLessThanOrEqual(b.totalBytes, 100)
        XCTAssertTrue(b.entries.allSatisfy { $0.text.utf8.count <= 22 })
        XCTAssertGreaterThanOrEqual(b.entries.count, 1)
    }

    func testRedaction() {
        var b = LogBuffer()
        b.append("Authorization: Bearer abc.DEF-123")
        b.append("setup token=SECRET123 name=x")
        b.append("GET https://user:hunter2@host.example/v1")
        let all = b.joined
        XCTAssertFalse(all.contains("abc.DEF-123"))
        XCTAssertFalse(all.contains("SECRET123"))
        XCTAssertFalse(all.contains("hunter2"))
        XCTAssertTrue(all.contains("host.example"))
    }

    func testJoinedForCopy() {
        var b = LogBuffer()
        b.append("a")
        b.append("b")
        XCTAssertEqual(b.joined, "a\nb")
    }
}
