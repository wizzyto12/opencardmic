import XCTest
@testable import OpenCardMic

final class PerfCachesTests: XCTestCase {
    private func name(_ i: Int) -> String { String(format: "20261201_10%02d%02d.asr", i / 60, i % 60) }

    private func serverCache(count: Int, hasMore: Bool) -> ServerListCache {
        var c = ServerListCache(serverKey: "k")
        let items = (0..<count).map {
            ServerRecording(id: String(format: "fb453273-2841-455a-b159-%012d", $0), name: name($0 + 10),
                            size: 100, durationS: 2, audioReady: true)
        }
        c.applyFirstPage(items: items, nextCursor: hasMore ? "next" : nil, hasMore: hasMore, at: Date())
        return c
    }

    func testIsAuthoritativeWithPrecomputedOldestMatchesTheScanningVersion() {
        for hasMore in [true, false] {
            let c = serverCache(count: 50, hasMore: hasMore)
            let oldest = hasMore ? c.oldestLoadedName : nil
            for i in 0..<80 {
                XCTAssertEqual(c.isAuthoritative(for: name(i), oldest: oldest), c.isAuthoritative(for: name(i)),
                               "hasMore=\(hasMore) i=\(i)")
            }
        }
        var unfetched = serverCache(count: 3, hasMore: true)
        unfetched.fetchedAt = nil
        XCTAssertFalse(unfetched.isAuthoritative(for: name(50), oldest: unfetched.oldestLoadedName))
    }

    func testMergeResultsUnchangedOnLargeListWithMorePages() {
        let c = serverCache(count: 300, hasMore: true)
        let rows = (0..<300).map {
            RecordingRow(cardSerial: "S", name: name($0), date: nil, durationS: 2, size: 100, state: .onServer)
        }
        let merged = UnifiedList.merge(selectedSerial: "S", rows: rows, running: false, device: nil, pending: [],
                                       server: c, confirmed: [], receipt: { _, _, _ in false })
        // names below the oldest loaded one (0..<10) are outside the window: state decides, so still on server
        XCTAssertEqual(merged.count, 310)
        for r in merged where r.name < name(10) { XCTAssertTrue(r.onServer, r.name) }
        XCTAssertEqual(merged.first?.name, name(309))
        XCTAssertTrue(merged.allSatisfy { $0.date != nil })
    }

    func testNameDateCacheParsesEachNameOnce() {
        var cache = NameDateCache()
        let a = cache.date(name(1)), b = cache.date(name(1)), bad = cache.date("junk.asr"), bad2 = cache.date("junk.asr")
        XCTAssertNotNil(a)
        XCTAssertEqual(a, b)
        XCTAssertEqual(a, RecordingName.date(from: name(1)))
        XCTAssertNil(bad)
        XCTAssertNil(bad2)
        XCTAssertEqual(cache.parses, 2)
        XCTAssertEqual(InlinePlaybackRules.cacheFileName(for: name(1), date: a), InlinePlaybackRules.cacheFileName(for: name(1)))
        XCTAssertNil(InlinePlaybackRules.cacheFileName(for: "junk.asr", date: bad))
    }

    func testCacheStoreCoalescesSupersededSavesAndKeepsOrder() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("perf-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RecordingsCacheStore(dir: dir)
        let gate = DispatchSemaphore(value: 0)
        // Occupy the serial queue so later saves pile up as pending.
        store.save([0], file: "a.json")
        DispatchQueue(label: "t").async { gate.signal() }
        gate.wait()
        store.waitUntilIdle()
        let base = store.encodeCount
        for i in 1...50 { store.save([i], file: "b.json") }
        store.waitUntilIdle()
        XCTAssertEqual(store.load([Int].self, file: "b.json"), [50])
        XCTAssertLessThan(store.encodeCount - base, 50, "superseded saves must not all be encoded")

        store.save([1], file: "c.json")
        store.remove(file: "c.json")
        store.waitUntilIdle()
        XCTAssertNil(store.load([Int].self, file: "c.json"))

        store.remove(file: "d.json")
        store.save([7], file: "d.json")
        store.waitUntilIdle()
        XCTAssertEqual(store.load([Int].self, file: "d.json"), [7])
    }
}
