import XCTest
@testable import OpenCardMic

final class RecordingsHomeLogicTests: XCTestCase {
    func testSpokenMetadataUsesFullDateAndExpandedSizeUnits() throws {
        XCTAssertEqual(Fmt.spokenDate(try recordingDate()), "November 20, 2026 at 14:05")
        XCTAssertEqual([1, 900, 185_000, 6_100_000].map(Fmt.spokenSize),
                       ["1 byte", "900 bytes", "185 kilobytes", "6.1 megabytes"])
    }

    func testDeviceCaptionDependsOnConfirmedDeviceCopies() {
        let device = row(device: true)
        let serverOnly = row(server: true, playable: true)

        XCTAssertEqual(HomeLogic.deviceCheckedCaption(rows: [serverOnly, device], checkedAt: checkedAt, now: now),
                       "Device checked just now")
        XCTAssertEqual(HomeLogic.deviceCheckedCaption(rows: [device], checkedAt: nil, now: now),
                       "Device checked earlier")
        XCTAssertNil(HomeLogic.deviceCheckedCaption(rows: [serverOnly], checkedAt: checkedAt, now: now))
    }

    func testServerRefreshNotesAndFreshnessDescribeSavedSnapshot() {
        let cases: [(ServerListStatus, ServerListNote?, ServerListFreshness)] = [
            (ServerListStatus(loadingFirst: true, fetchedAt: checkedAt, hasCache: true),
             ServerListNote(text: "Server list last updated just now.", retry: false), .savedAt(checkedAt)),
            (ServerListStatus(lastRefreshFailed: true, fetchedAt: checkedAt, hasCache: true),
             ServerListNote(text: "Couldn't refresh server recordings. Last updated just now.", retry: true),
             .savedAt(checkedAt)),
            (ServerListStatus(loadingFirst: true, hasCache: true),
             ServerListNote(text: "Showing saved server recordings.", retry: false), .saved),
            (ServerListStatus(lastRefreshFailed: true, hasCache: true),
             ServerListNote(text: "Couldn't refresh server recordings. Showing saved recordings.", retry: true), .saved),
            (ServerListStatus(fetchedAt: checkedAt, hasCache: true), nil, .current),
            (ServerListStatus(lastRefreshFailed: true), nil, .current)
        ]
        for (status, note, freshness) in cases {
            XCTAssertEqual(HomeLogic.serverListNote(status, configured: true, now: now), note)
            XCTAssertEqual(HomeLogic.freshness(status, configured: true), freshness)
        }

        let stale = ServerListStatus(lastRefreshFailed: true, fetchedAt: checkedAt, hasCache: true)
        XCTAssertNil(HomeLogic.serverListNote(stale, configured: false, now: now))
        XCTAssertEqual(HomeLogic.freshness(stale, configured: false), .current)
    }

    func testFooterKeepsInitialAndPagingFailuresDistinctFromEmpty() {
        let initialLoading = ServerListStatus(loadingFirst: true)
        let initialFailed = ServerListStatus(lastRefreshFailed: true)
        let paging = ServerListStatus(loadingMore: true, hasMore: true, hasCache: true)
        let pagingFailed = ServerListStatus(loadMoreFailed: true, hasMore: true, hasCache: true)
        let refreshFailed = ServerListStatus(lastRefreshFailed: true, loadMoreFailed: true, hasCache: true)
        let finished = ServerListStatus(hasCache: true)

        XCTAssertEqual(footer(initialLoading, rows: 0), .loadingServer)
        XCTAssertEqual(footer(initialLoading, rows: 2), .loadingServer)
        XCTAssertEqual(footer(initialFailed, rows: 0), .serverFailed)
        XCTAssertEqual(footer(initialFailed, rows: 2), .serverFailed)
        XCTAssertEqual(footer(paging, rows: 20), .loadingMore)
        XCTAssertEqual(footer(pagingFailed, rows: 20), .moreFailed)
        XCTAssertNotNil(HomeLogic.serverListNote(refreshFailed, configured: true, now: now))
        XCTAssertEqual(footer(refreshFailed, rows: 0), .none,
                       "The first-page failure note takes priority over paging errors and generic empty")
        XCTAssertEqual(footer(finished, rows: 20), .none)
        XCTAssertEqual(footer(finished, rows: 0), .empty)
        XCTAssertEqual(footer(initialFailed, configured: false, rows: 0), .empty)
        XCTAssertEqual(footer(paging, configured: false, rows: 2), .none)
    }

    func testPagingStartsInLastTenRowsAndStaysBlockedUntilFailureClears() {
        var status = ServerListStatus(hasMore: true, hasCache: true)
        XCTAssertFalse(HomeLogic.shouldLoadMore(index: 9, count: 20, status))
        XCTAssertTrue(HomeLogic.shouldLoadMore(index: 10, count: 20, status))
        XCTAssertTrue(HomeLogic.shouldLoadMore(index: 0, count: 4, status))

        status.loadingFirst = true
        XCTAssertFalse(HomeLogic.shouldLoadMore(index: 19, count: 20, status))
        status.loadingFirst = false
        status.loadingMore = true
        XCTAssertFalse(HomeLogic.shouldLoadMore(index: 19, count: 20, status))
        status.loadingMore = false
        status.loadMoreFailed = true
        XCTAssertFalse(HomeLogic.shouldLoadMore(index: 19, count: 20, status))
        XCTAssertFalse(HomeLogic.shouldLoadMore(index: 18, count: 20, status))
        status.loadMoreFailed = false
        XCTAssertTrue(HomeLogic.shouldLoadMore(index: 19, count: 20, status))
        status.hasMore = false
        XCTAssertFalse(HomeLogic.shouldLoadMore(index: 19, count: 20, status))
    }

    func testAccessibleNamedActionsFollowPlaybackPhase() {
        let phases: [RowPlayback] = [.idle, .paused, .playing, .loading, .failed]
        XCTAssertEqual(phases.map(HomeLogic.playActionName),
                       ["Play recording", "Play recording", "Pause playback", "Cancel loading", "Retry playback"])
    }

    func testAccessibleLabelOrdersAllLocationsBeforeTransferPlaybackAndFailure() throws {
        let recording = row(date: try recordingDate(), device: true, phone: true, server: true,
                            transfer: .uploading, failure: "HTTP 500", playable: true)

        XCTAssertEqual(label(recording, phase: .paused, fraction: 0.5,
                             deviceCheckedAt: checkedAt, freshness: .savedAt(checkedAt)),
                       "November 20, 2026 at 14:05. Duration: 2 minutes. Size: 6.1 megabytes. " +
                       "On device at last check, just now. On iPhone. On server. Server list last updated just now. " +
                       "Uploading to server. Paused, 1 minute of 2 minutes. Transfer error: HTTP 500.")
    }

    func testAccessibleQueueAndUnknownLocationDoNotInventConfirmedCopies() {
        XCTAssertEqual(label(row(phone: true, transfer: .queuedUpload)),
                       metadata + "On iPhone. Waiting to upload to server. Playback unavailable.")
        XCTAssertEqual(label(row(phone: true)),
                       metadata + "On iPhone, waiting to upload. Playback unavailable.")
        XCTAssertEqual(label(row(device: true, transfer: .queuedDownload)),
                       metadata + "On device at last check. Waiting to download from device this sync. Playback unavailable.")
        XCTAssertEqual(label(row(transfer: .downloading(0.429)), phase: .playing),
                       metadata + "Location not confirmed. Downloading from device, 42 percent. Playback unavailable.")
    }

    func testAccessiblePlaybackAndSavedServerFallbackUseExactClauses() {
        let recording = row(server: true, playable: true)
        let phases: [RowPlayback] = [.idle, .playing, .loading, .failed]
        XCTAssertEqual(phases.map { label(recording, phase: $0, fraction: 0.25) },
                       [
                           metadata + "On server. Ready to play.",
                           metadata + "On server. Playing, 30 seconds of 2 minutes.",
                           metadata + "On server. Loading audio.",
                           metadata + "On server. Playback failed."
                       ])
        XCTAssertEqual(label(recording, freshness: .saved),
                       metadata + "On server. Showing saved server recordings. Ready to play.")
    }

    private let recordingName = "20261120_140500.asr"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var checkedAt: Date { now.addingTimeInterval(-30) }
    private var metadata: String { "20261120_140500.asr. Duration: 2 minutes. Size: 6.1 megabytes. " }

    private func recordingDate() throws -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 14, minute: 5)))
    }

    private func row(date: Date? = nil, device: Bool = false, phone: Bool = false, server: Bool = false,
                     transfer: Transfer = .none, failure: String? = nil, playable: Bool = false) -> UnifiedRow {
        return UnifiedRow(id: "test/\(recordingName)", name: recordingName, date: date, durationS: 120, size: 6_100_000,
                          onDevice: device, onPhone: phone, onServer: server, serverID: nil, transfer: transfer,
                          failure: failure, playable: playable, fromSelectedDevice: device)
    }

    private func footer(_ status: ServerListStatus, configured: Bool = true, rows: Int) -> ListFooter {
        let note = HomeLogic.serverListNote(status, configured: configured, now: now)
        return HomeLogic.listFooter(status, configured: configured, rowCount: rows, noteShown: note != nil)
    }

    private func label(_ row: UnifiedRow, phase: RowPlayback = .idle, fraction: Double = 0,
                       deviceCheckedAt: Date? = nil, freshness: ServerListFreshness = .current) -> String {
        return HomeLogic.recordingAccessibility(row: row, playback: phase, fraction: fraction,
                                                deviceCheckedAt: deviceCheckedAt, freshness: freshness, now: now)
    }
}
