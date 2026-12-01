import XCTest
@testable import OpenCardMic

final class DeviceStorageTests: XCTestCase {
    private func ascii(_ s: String) -> [UInt8] { return Array(s.utf8) }

    func testLiveE8Reply() {
        let payload: [UInt8] = [0x0d, 0x00] + ascii("224/60802528")
        let s = CardProtocol.parseStorage(payload)
        XCTAssertEqual(s?.usedKB, 224)
        XCTAssertEqual(s?.totalKB, 60_802_528)
        XCTAssertEqual(s?.freeKB, 60_802_304)
        XCTAssertFalse(s?.isLow ?? true)
    }

    func testWrongLengthByteIsToleratedAndPaddingIgnored() {
        XCTAssertEqual(CardProtocol.parseStorage([0x00, 0x03] + ascii("10/100"))?.totalKB, 100)
        XCTAssertEqual(CardProtocol.parseStorage([0xFF, 0x03] + ascii("10/100"))?.totalKB, 100)
        XCTAssertEqual(CardProtocol.parseStorage([0x08, 0x00] + ascii("10/100") + [0, 0])?.totalKB, 100)
        XCTAssertEqual(CardProtocol.parseStorage([0x06, 0x00] + ascii("10/100") + ascii("junk"))?.usedKB, 10)
    }

    func testMalformedRepliesGiveNil() {
        let bad: [[UInt8]] = [
            [], [0x01], [0x01, 0x00],
            [0x03, 0x00] + ascii("abc"),
            [0x04, 0x00] + ascii("1/"),
            [0x04, 0x00] + ascii("/100"),
            [0x07, 0x00] + ascii("1/2/3  "),
            [0x06, 0x00] + ascii("1/0"),
            [0x07, 0x00] + ascii("200/100"),
            [0x06, 0x00] + ascii("-5/100"),
            [0x1c, 0x00] + ascii("99999999999999999999/100000"),
            [0x05, 0x00, 0xFF, 0xFE, 0x2F, 0x31, 0x30]
        ]
        for p in bad { XCTAssertNil(CardProtocol.parseStorage(p), CardProtocol.hex(p)) }
    }

    func testFallbackFromDeviceInfoTail() {
        XCTAssertEqual(CardProtocol.parseStorage(deviceInfoTail: "v19.29.26224/60802528")?.usedKB, 224)
        XCTAssertEqual(CardProtocol.parseStorage(deviceInfoTail: "V01.02.030/1000")?.totalKB, 1000)
        XCTAssertEqual(CardProtocol.parseStorage(deviceInfoTail: "224/60802528")?.totalKB, 60_802_528)
        XCTAssertNil(CardProtocol.parseStorage(deviceInfoTail: "v19.29.26"))
        XCTAssertNil(CardProtocol.parseStorage(deviceInfoTail: ""))
        let payload: [UInt8] = [0x00, 0x01, 0x00, 0x3f, 0x00, 0x02, 0x04] + ascii("v19.29.26224/60802528")
        XCTAssertEqual(CardProtocol.parseDeviceInfo(payload)?.storage?.totalKB, 60_802_528)
    }

    func testE8IsAllowedReadOnlyAndDeleteStaysForbidden() throws {
        XCTAssertNoThrow(try CardProtocol.validate([0xE8]))
        XCTAssertThrowsError(try CardProtocol.validate([0xE8, 0x01]))
        for forbidden: [UInt8] in [[0x05], [0x05, 0x01], [0x02], [0x01], [0x09], [0xE9, 0xFF], [0x0B, 0x00]] {
            XCTAssertThrowsError(try CardProtocol.validate(forbidden), CardProtocol.hex(forbidden))
        }
    }

    func testLowStorageThreshold() {
        XCTAssertTrue(StorageInfo(usedKB: 95, totalKB: 100)!.isLow)
        XCTAssertFalse(StorageInfo(usedKB: 90, totalKB: 100)!.isLow)
        XCTAssertTrue(StorageInfo(usedKB: 100, totalKB: 100)!.isLow)
    }

    func testFormatting() {
        let s = StorageInfo(usedKB: 19_000_000, totalKB: 60_802_528)!
        XCTAssertEqual(Fmt.storageCompact(StorageInfo(usedKB: 224, totalKB: 60_802_528)!), "58 GB · 99% free")
        XCTAssertEqual(Fmt.storageSize(kb: 60_802_528), "58 GB")
        XCTAssertEqual(Fmt.storageSize(kb: 512), "512 KB")
        XCTAssertEqual(Fmt.storageSize(kb: 2048), "2 MB")
        XCTAssertEqual(Fmt.storageFreeText(s), "\(Fmt.storageSize(kb: s.freeKB)) free of 58 GB")
    }

    func testSnapshotPersistsAndOldMetaStillDecodes() throws {
        let snap = StorageSnapshot(info: StorageInfo(usedKB: 1, totalKB: 10)!, at: Date(timeIntervalSince1970: 1_800_000_000))
        let meta = CardMeta(battery: 50, charging: false, firmware: "v1", lastSeen: nil, storage: snap)
        let back = try JSONDecoder().decode(CardMeta.self, from: JSONEncoder().encode(meta))
        XCTAssertEqual(back, meta)
        let old = Data("{\"battery\":40,\"charging\":true}".utf8)
        let decoded = try JSONDecoder().decode(CardMeta.self, from: old)
        XCTAssertEqual(decoded.battery, 40)
        XCTAssertNil(decoded.storage)
    }
}
