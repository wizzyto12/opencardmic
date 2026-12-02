import XCTest
@testable import OpenCardMic

final class UnifiedRecordingsListTests: XCTestCase {
    func testMergeUnionsAllSourcesNewestFirstWithSelectedListingAndPendingOnlyLocations() {
        let serverOnly = serverRecording(5)
        let deviceOnly = deviceFile(4)
        let otherPhone = row(3, serial: other)
        let shared = row(2)
        let rowOnly = row(1, state: .pendingUpload)
        let merged = merge(
            rows: [rowOnly, shared],
            device: listing([deviceFile(2), deviceOnly]),
            pending: [(id: RecordingID(cardSerial: other, name: otherPhone.name), size: otherPhone.size),
                      (id: RecordingID(cardSerial: selected, name: shared.name), size: shared.size)],
            server: cache([serverOnly, serverRecording(2)])
        )

        XCTAssertEqual(merged.map(\.id), [serverOnly.id, "\(selected)/\(deviceOnly.name)",
                                          otherPhone.id, shared.id, rowOnly.id])
        XCTAssertEqual(merged.filter(\.onDevice).map(\.id), ["\(selected)/\(deviceOnly.name)", shared.id])
        XCTAssertEqual(merged.filter(\.onPhone).map(\.id), [otherPhone.id, shared.id])
        XCTAssertEqual(merged.filter(\.onServer).map(\.id), [serverOnly.id, shared.id])
        XCTAssertEqual(merged.filter(\.playable).map(\.id), [serverOnly.id, shared.id])
    }

    func testSameNameOnTwoDevicesMatchesServerOnceAndSelectedDeviceWins() {
        let local = row(2)
        let notSelected = row(2, serial: other)
        let serverItem = serverRecording(2)
        let inventory = listing([deviceFile(2)])

        let initial = merge(rows: [notSelected, local], device: inventory)
        let refreshed = merge(rows: [local, notSelected], device: inventory, server: cache([serverItem]))
        let changedSelection = merge(selection: other, rows: [local, notSelected],
                                     device: inventory, server: cache([serverItem]))

        XCTAssertEqual(initial.map(\.id), [notSelected.id, local.id])
        XCTAssertEqual(refreshed.map(\.id), initial.map(\.id), "Refresh must preserve both row IDs")
        XCTAssertEqual(refreshed.filter(\.onDevice).map(\.id), [local.id])
        XCTAssertEqual(refreshed.filter { $0.serverID == serverItem.id }.map(\.id), [local.id])
        XCTAssertEqual(changedSelection.map(\.id), initial.map(\.id))
        XCTAssertEqual(changedSelection.filter(\.onDevice).map(\.id), [], "Ignore a listing for another serial")
        XCTAssertEqual(changedSelection.filter { $0.serverID == serverItem.id }.map(\.id), [notSelected.id])
    }

    func testMergeDoesNotInferDevicePresenceFromFailedRowWithoutListing() {
        let failed = RecordingRow(cardSerial: other, name: "unrecognized.asr", date: nil,
                                  durationS: 0, size: 8000, state: .failed("Invalid recording name"))
        let merged = merge(rows: [row(1, state: .uploaded), failed])

        XCTAssertEqual(merged.map(\.id), ["\(selected)/20261120_120001.asr", failed.id])
        XCTAssertEqual(merged.filter(\.onDevice).map(\.id), [],
                       "No listing means no confirmed device copies, including failed rows from other serials")
    }

    func testServerMatchingRequiresSameNameAndExactSizeOrReceipt() throws {
        let exactSize = row(6)
        let withReceipt = row(5)
        let wrongSizeReceipt = row(4)
        let wrongSerialReceipt = row(3)
        let otherNameSameSize = row(1, size: 12_000)
        let exact = serverRecording(6)
        let receipted = serverRecording(5, size: 12_000, ready: false)
        let notReceipted = serverRecording(4, size: 12_000)
        let otherSerial = serverRecording(3, size: 12_000)
        let differentName = serverRecording(2, size: 12_000)
        var receipts = ReceiptStore()
        receipts.add(server: serverKey, serial: selected, name: withReceipt.name, size: receipted.size)
        receipts.add(server: serverKey, serial: selected, name: wrongSizeReceipt.name, size: 16_000)
        receipts.add(server: serverKey, serial: other, name: wrongSerialReceipt.name, size: otherSerial.size)
        receipts.add(server: serverKey, serial: selected, name: differentName.name, size: differentName.size)

        let merged = merge(rows: [exactSize, withReceipt, wrongSizeReceipt, wrongSerialReceipt, otherNameSameSize],
                           server: cache([exact, receipted, notReceipted, otherSerial, differentName]),
                           receipts: receipts)

        XCTAssertEqual(Set(merged.map(\.id)), [exactSize.id, withReceipt.id, wrongSizeReceipt.id,
                                              wrongSerialReceipt.id, otherNameSameSize.id,
                                              notReceipted.id, otherSerial.id, differentName.id])
        XCTAssertEqual(merged.count, 8)
        XCTAssertEqual(merged.filter(\.onServer).map(\.id),
                       [exactSize.id, withReceipt.id, notReceipted.id, otherSerial.id, differentName.id])
        XCTAssertEqual(try XCTUnwrap(merged.first { $0.id == withReceipt.id }).serverID, receipted.id)
        XCTAssertEqual(merged.filter(\.playable).map(\.id),
                       [exactSize.id, notReceipted.id, otherSerial.id, differentName.id],
                       "A matched item with audio_ready=false is on server but cannot play")
    }

    func testOneLocalRowCannotAbsorbTwoServerIDs() {
        let local = row(2)
        let current = serverRecording(2)
        let otherGeneration = ServerRecording(id: "169fa592-629e-4efb-9619-ea2008cd28a0",
                                               name: current.name, size: current.size, durationS: 2, audioReady: true)
        let merged = merge(rows: [local], server: cache([current, otherGeneration]))

        XCTAssertEqual(merged.map(\.id), [otherGeneration.id, local.id])
        XCTAssertEqual(merged.map(\.serverID), [otherGeneration.id, current.id])
        XCTAssertEqual(merged.filter(\.onDevice).map(\.id), [])
    }

    func testServerAuthorityHidesDeletedStatesOnlyInsideLoadedWindowAndKeepsNewConfirmation() {
        let deletedUploaded = row(6, state: .uploaded)
        let deletedOnServer = row(5, state: .onServer)
        let newUpload = row(4, state: .uploaded)
        let boundary = serverRecording(3)
        let olderUnloaded = row(2, state: .onServer)
        let invalid = RecordingRow(cardSerial: selected, name: "bad.ogg", date: nil,
                                   durationS: 0, size: 8000, state: .onServer)
        let rows = [deletedUploaded, deletedOnServer, newUpload, olderUnloaded, invalid]
        let confirmed: Set<String> = [newUpload.id, invalid.id]

        let merged = merge(rows: rows, server: cache([boundary], cursor: "older"), confirmed: confirmed)
        XCTAssertEqual(merged.filter(\.onServer).map(\.id), [newUpload.id, boundary.id, olderUnloaded.id, invalid.id])
        XCTAssertEqual(merged.filter(\.playable).map(\.id), [newUpload.id, boundary.id, olderUnloaded.id],
                       "A confirmed but invalid filename is still not playable")

        let complete = merge(rows: rows, server: cache([boundary]), confirmed: confirmed)
        XCTAssertEqual(complete.filter(\.onServer).map(\.id), [newUpload.id, boundary.id, invalid.id])
    }

    func testTransferAndErrorMappingKeepsQueueConditionalOnRunning() {
        let rows = [row(5, state: .downloading(0.42)), row(4, state: .uploading),
                    row(3, state: .waiting), row(2, state: .pendingUpload), row(1, state: .failed("HTTP 500"))]
        let running = merge(rows: rows, running: true)
        let stopped = merge(rows: rows)

        XCTAssertEqual(running.map(\.transfer), [.downloading(0.42), .uploading, .queuedDownload, .queuedUpload, .none])
        XCTAssertEqual(stopped.map(\.transfer), [.downloading(0.42), .uploading, .none, .none, .none])
        XCTAssertEqual(running.map(\.failure), [nil, nil, nil, nil, "HTTP 500"])
        XCTAssertEqual(running.filter(\.onPhone).map(\.id), [], "Transfer state is not evidence of a complete local file")
    }

    func testDeviceListingRemovalKeepsOtherFilesAndLastCheckedTimestamp() {
        let removed = deviceFile(3)
        let kept = deviceFile(2)
        var inventory = listing([removed, kept])

        inventory.remove(name: removed.name)

        XCTAssertFalse(inventory.contains(removed.name))
        XCTAssertTrue(inventory.contains(kept.name))
        XCTAssertEqual(inventory, listing([kept]))
    }

    private let selected = "ZZZZ000000000001"
    private let other = "AAAA000000000001"
    private let serverKey = "url:https://example.invalid"
    private let checkedAt = Date(timeIntervalSince1970: 1_800_000_000)

    private func filename(_ seconds: Int) -> String {
        return "20261120_12000\(seconds).asr"
    }

    private func row(_ time: Int, serial: String? = nil, size: Int = 8000,
                     state: RecordingState = .waiting) -> RecordingRow {
        return RecordingRow(cardSerial: serial ?? selected, name: filename(time), date: nil,
                            durationS: 2, size: size, state: state)
    }

    private func deviceFile(_ time: Int) -> DeviceFile {
        return DeviceFile(name: filename(time), size: 8000, durationS: 2)
    }

    private func listing(_ files: [DeviceFile]) -> DeviceListing {
        return DeviceListing(serial: selected, checkedAt: checkedAt, files: files)
    }

    private func serverRecording(_ time: Int, size: Int = 8000, ready: Bool = true) -> ServerRecording {
        return ServerRecording(id: "fb453273-2841-455a-b159-0aab14e9cb0\(time)", name: filename(time),
                               size: size, durationS: 2, audioReady: ready)
    }

    private func cache(_ items: [ServerRecording], cursor: String? = nil) -> ServerListCache {
        var cache = ServerListCache(serverKey: serverKey)
        cache.applyFirstPage(items: items, nextCursor: cursor, hasMore: cursor != nil, at: checkedAt)
        return cache
    }

    private func merge(selection: String? = nil, rows: [RecordingRow], running: Bool = false,
                       device: DeviceListing? = nil, pending: [(id: RecordingID, size: Int)] = [],
                       server: ServerListCache? = nil, confirmed: Set<String> = [],
                       receipts: ReceiptStore = ReceiptStore()) -> [UnifiedRow] {
        return UnifiedList.merge(selectedSerial: selection ?? selected, rows: rows, running: running,
                                 device: device, pending: pending, server: server, confirmed: confirmed,
                                 receipt: { receipts.contains(servers: [self.serverKey], serial: $0, name: $1, size: $2) })
    }
}
