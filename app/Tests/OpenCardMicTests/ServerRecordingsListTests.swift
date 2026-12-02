import XCTest
@testable import OpenCardMic

final class ServerRecordingsListTests: XCTestCase {
    func testParsesPhoneListWireResponseInOrder() throws {
        let newer = recording(2)
        let older = recording(1, duration: nil, ready: false)
        let body = try wirePage([wireItem(newer), wireItem(older)], cursor: "opaque", hasMore: true)

        XCTAssertEqual(ServerListParser.parse(status: 200, body: body),
                       .page(items: [newer, older], nextCursor: "opaque", hasMore: true))
    }

    func testDropsInvalidItemsWithoutLosingValidNeighbors() throws {
        let newer = recording(6)
        let older = recording(1)
        var badID = wireItem(recording(5))
        badID["id"] = "not-a-uuid"
        var badName = wireItem(recording(4))
        badName["name"] = "20261120_120004.ogg"
        var badSize = wireItem(recording(3))
        badSize["size"] = -1
        var badAudioReady = wireItem(recording(2))
        badAudioReady["audio_ready"] = "true"
        let body = try wirePage([wireItem(newer), badID, badName, badSize, badAudioReady, wireItem(older)])

        XCTAssertEqual(ServerListParser.parse(status: 200, body: body),
                       .page(items: [newer, older], nextCursor: nil, hasMore: false))
    }

    func testDropsItemWithNumericAudioReady() throws {
        let valid = recording(2)
        var invalid = wireItem(recording(1))
        invalid["audio_ready"] = 1
        let body = try wirePage([wireItem(valid), invalid])

        XCTAssertEqual(ServerListParser.parse(status: 200, body: body),
                       .page(items: [valid], nextCursor: nil, hasMore: false),
                       "audio_ready must be a JSON boolean; the number 1 is not true on the wire")
    }

    func testRejectsMalformedPageEnvelope() throws {
        for (description, body) in [
            ("more pages with null cursor", try wirePage([], hasMore: true)),
            ("top-level array", Data("[]".utf8)),
            ("non-array items", Data(#"{"items":{},"next_cursor":null,"has_more":false}"#.utf8)),
            ("numeric has_more", Data(#"{"items":[],"next_cursor":"opaque","has_more":1}"#.utf8))
        ] {
            XCTAssertEqual(ServerListParser.parse(status: 200, body: body), .malformed, description)
        }
    }

    func testDistinguishesUnauthorizedAndOtherHTTPFailures() {
        XCTAssertEqual(ServerListParser.parse(status: 401, body: Data(#"{"error":"unauthorized"}"#.utf8)),
                       .unauthorized)
        XCTAssertEqual(ServerListParser.parse(status: 403, body: Data(#"{"error":"forbidden"}"#.utf8)),
                       .other(403))
    }

    func testPartialRefreshPreservesOnlyOlderPagesAndTheirCursor() {
        let deleted = recording(5)
        let refreshed = recording(4, ready: false)
        let older = recording(2)
        var cache = ServerListCache(serverKey: "test")
        cache.applyFirstPage(items: [deleted, recording(4)], nextCursor: "initial", hasMore: true, at: fetchedAt)
        XCTAssertTrue(cache.appendPage(items: [older], nextCursor: "after-older", hasMore: true, after: "initial"))
        cache.markRefreshFailed()
        let refreshAt = fetchedAt.addingTimeInterval(60)

        cache.applyFirstPage(items: [recording(6), refreshed, refreshed],
                             nextCursor: "fresh", hasMore: true, at: refreshAt)

        XCTAssertEqual(cache.items, [recording(6), refreshed, older])
        XCTAssertEqual(cache.nextCursor, "after-older")
        XCTAssertTrue(cache.hasMore)
        XCTAssertFalse(cache.lastRefreshFailed)
        XCTAssertEqual(cache.fetchedAt, refreshAt)
    }

    func testPartialRefreshRetainsOlderRowsWhenPreviousPaginationReachedEnd() {
        let newest = recording(3)
        let older = recording(1)
        var cache = ServerListCache(serverKey: "test")
        cache.applyFirstPage(items: [newest], nextCursor: "initial", hasMore: true, at: fetchedAt)
        XCTAssertTrue(cache.appendPage(items: [older], nextCursor: nil, hasMore: false, after: "initial"))

        cache.applyFirstPage(items: [newest], nextCursor: "refreshed", hasMore: true,
                             at: fetchedAt.addingTimeInterval(60))

        XCTAssertEqual(cache.items, [newest, older],
                       "A partial refresh must keep older loaded rows even after paging reached the end")
        XCTAssertNil(cache.nextCursor)
        XCTAssertFalse(cache.hasMore)
    }

    func testPartialRefreshUsesFreshCursorWhenNoOlderRowsWereKept() {
        let fresh = recording(1)
        var cache = ServerListCache(serverKey: "test")
        cache.applyFirstPage(items: [recording(2)], nextCursor: "old", hasMore: true, at: fetchedAt)

        cache.applyFirstPage(items: [fresh], nextCursor: "fresh", hasMore: true, at: fetchedAt)

        XCTAssertEqual(cache.items, [fresh])
        XCTAssertEqual(cache.nextCursor, "fresh")
        XCTAssertTrue(cache.hasMore)
    }

    func testCompleteRefreshRemovesOldRowsAndMakesAllNamesAuthoritative() {
        let remaining = recording(5)
        let deletedOlder = recording(2)
        var cache = ServerListCache(serverKey: "test")
        cache.applyFirstPage(items: [remaining, deletedOlder], nextCursor: "initial", hasMore: true, at: fetchedAt)

        cache.applyFirstPage(items: [remaining], nextCursor: nil, hasMore: false, at: fetchedAt)

        XCTAssertEqual(cache.items, [remaining])
        XCTAssertNil(cache.nextCursor)
        XCTAssertFalse(cache.hasMore)
        XCTAssertTrue(cache.isAuthoritative(for: deletedOlder.name))
    }

    func testAppendRejectsStaleCursorAndDeduplicatesByIDForMatchingCursor() {
        let first = recording(4)
        let older = recording(3)
        var cache = ServerListCache(serverKey: "test")
        cache.applyFirstPage(items: [first], nextCursor: "current", hasMore: true, at: fetchedAt)
        let before = cache

        XCTAssertFalse(cache.appendPage(items: [older], nextCursor: nil, hasMore: false, after: "stale"))
        XCTAssertEqual(cache, before)

        XCTAssertTrue(cache.appendPage(items: [recording(4, ready: false), older], nextCursor: "next",
                                       hasMore: true, after: "current"))
        XCTAssertEqual(cache.items, [first, older])
        XCTAssertEqual(cache.nextCursor, "next")
        XCTAssertTrue(cache.canLoadMore)
    }

    func testAppendCapsCacheAtTwoThousandWithoutClaimingDiscardedRowsAreAbsent() {
        let ordered = (0...2000).reversed().map { self.recording($0) }
        var cache = ServerListCache(serverKey: "test")
        cache.applyFirstPage(items: Array(ordered.prefix(1999)), nextCursor: "initial", hasMore: true, at: fetchedAt)

        XCTAssertTrue(cache.appendPage(items: Array(ordered.suffix(2)), nextCursor: nil,
                                       hasMore: false, after: "initial"))

        XCTAssertEqual(cache.items, Array(ordered.prefix(2000)))
        XCTAssertFalse(cache.canLoadMore)
        XCTAssertTrue(cache.hasMore)
        XCTAssertFalse(cache.isAuthoritative(for: recording(0).name))
    }

    func testRefreshFailureKeepsItemsCursorAndAuthoritativeWindow() {
        let oldest = recording(2)
        let newer = recording(4)
        var cache = ServerListCache(serverKey: "test")
        XCTAssertFalse(cache.isAuthoritative(for: newer.name), "A never-fetched list cannot prove absence")
        cache.applyFirstPage(items: [newer, oldest], nextCursor: "next", hasMore: true, at: fetchedAt)
        var expected = cache
        expected.lastRefreshFailed = true

        cache.markRefreshFailed()

        XCTAssertEqual(cache, expected)
        XCTAssertFalse(cache.isAuthoritative(for: recording(1).name))
        XCTAssertTrue(cache.isAuthoritative(for: oldest.name))
        XCTAssertTrue(cache.isAuthoritative(for: recording(3).name))
        XCTAssertTrue(cache.isAuthoritative(for: recording(5).name))
    }

    private let fetchedAt = Date(timeIntervalSince1970: 1_800_000_000)

    private func recording(_ index: Int, duration: Int? = 2, ready: Bool = true) -> ServerRecording {
        let time = (12 + index / 3600) * 10000 + (index / 60 % 60) * 100 + index % 60
        return ServerRecording(id: String(format: "7f8e394f-35ab-4ab1-b2c4-%012d", index),
                               name: "20261120_\(time).asr", size: 8000, durationS: duration, audioReady: ready)
    }

    private func wireItem(_ item: ServerRecording) -> [String: Any] {
        [
            "id": item.id, "name": item.name, "stem": String(item.name.dropLast(4)),
            "recorded_at_local": "2026-11-20T12:00:\(item.name.dropLast(4).suffix(2))",
            "size": item.size, "duration_sec": item.durationS.map { $0 as Any } ?? NSNull(),
            "ogg_ready": item.audioReady, "audio_ready": item.audioReady,
            "call": NSNull(), "consumers": ["downloaded": 0, "processed": 0]
        ]
    }

    private func wirePage(_ items: [[String: Any]], cursor: String? = nil, hasMore: Bool = false) throws -> Data {
        return try JSONSerialization.data(withJSONObject: [
            "items": items, "next_cursor": cursor as Any? ?? NSNull(), "has_more": hasMore
        ])
    }
}
