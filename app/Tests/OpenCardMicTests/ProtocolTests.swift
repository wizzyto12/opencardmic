import XCTest
@testable import OpenCardMic

final class ProtocolTests: XCTestCase {
    func testDeviceInfoParsesV14AndV19Firmware() {
        let head: [UInt8] = [0, 0, 0, 0x21, 0, 2, 4]
        for (tail, ver, used, total) in [("v14.29.26416/60802528", "v14.29.26", 416, 60802528),
                                         ("v19.29.26224/60802528", "v19.29.26", 224, 60802528)] {
            let info = CardProtocol.parseDeviceInfo(head + Array(tail.utf8))
            XCTAssertEqual(info?.version, ver)
            XCTAssertEqual(info?.battery, 0x21)
            let s = CardProtocol.parseStorage(deviceInfoTail: info?.tailText ?? "")
            XCTAssertEqual(s?.usedKB, used)
            XCTAssertEqual(s?.totalKB, total)
        }
    }

    private func assertAllowed(_ frame: [UInt8], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNoThrow(try CardProtocol.validate(frame), file: file, line: line)
    }

    private func assertRejected(_ frame: [UInt8], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try CardProtocol.validate(frame), file: file, line: line)
    }

    func testAllowlistAccepts() {
        assertAllowed([0x0B, 0x01])
        assertAllowed([0xE5, 0x65, 0x00, 0x00, 0x01])
        assertAllowed([0x03])
        assertAllowed([0x04, 0x03, 0x41, 0x42, 0x43])
        assertAllowed([0x0A, 0x00])
        assertAllowed([0x24])
        assertAllowed([0xE1])
    }

    func testAllowlistRejectsDangerousAndMalformed() {
        assertRejected([])
        assertRejected([0x05, 0x03, 0x41, 0x42, 0x43])
        assertRejected([0x0B, 0x00])
        assertRejected([0x0B])
        assertRejected([0xE6, 0x01])
        assertRejected([0xF6, 0x00])
        assertRejected([0xE9, 0xFF])
        assertRejected([0x09])
        assertRejected([0x01, 0x00, 0x3C])
        assertRejected([0x02, 0x00])
        assertRejected([0x06, 0x00, 0x41])
        assertRejected([0x04])
        assertRejected([0x04, 0x05, 0x41])
        assertRejected([0xE5, 0x01, 0x02, 0x03])
        assertRejected([0x0A, 0x01])
        assertRejected([0x03, 0x00])
        assertRejected([0x24, 0x00])
    }

    func testEncodeFetch() throws {
        let frame = try CardProtocol.encodeFetch("REC_0001")
        XCTAssertEqual(frame, [0x04, 0x08, 0x52, 0x45, 0x43, 0x5F, 0x30, 0x30, 0x30, 0x31])
        XCTAssertNoThrow(try CardProtocol.validate(frame))
        XCTAssertThrowsError(try CardProtocol.encodeFetch(""))
        XCTAssertThrowsError(try CardProtocol.encodeFetch(String(repeating: "a", count: 256)))
    }

    func testEncodeRtcBigEndian() {
        XCTAssertEqual(CardProtocol.encodeRtc(0x01020304), [0xE5, 0x01, 0x02, 0x03, 0x04])
    }

    func testParseFileListPageLiveExample() {
        let name = Array("20261028_220510.asr".utf8)
        let payload: [UInt8] = [0x01, 0x00, 0x03, 0x8A, 0x13] + name + [0x00, 0x37, 0x4C, 0x40]
        let page = CardProtocol.parseFileListPage(payload)
        XCTAssertEqual(page.count, 1)
        XCTAssertFalse(page.truncated)
        XCTAssertEqual(page.entries.count, 1)
        XCTAssertEqual(page.entries[0].name, "20261028_220510.asr")
        XCTAssertEqual(page.entries[0].durationS, 906)
        XCTAssertEqual(page.entries[0].size, 3624000)
        XCTAssertEqual(page.entries[0].index, 0)
    }

    func testParseFileListPageMissingSizeBytesIsTruncated() {
        let name = Array("20261028_220510.asr".utf8)
        let payload: [UInt8] = [0x01, 0x00, 0x03, 0x8A, 0x13] + name + [0x00, 0x37]
        let page = CardProtocol.parseFileListPage(payload)
        XCTAssertTrue(page.truncated)
        XCTAssertEqual(page.count, 1)
    }

    func testParseFileListEmptyAndTruncated() {
        let empty = CardProtocol.parseFileListPage([0x00])
        XCTAssertEqual(empty.count, 0)
        XCTAssertFalse(empty.truncated)
        XCTAssertTrue(empty.entries.isEmpty)

        let cut = CardProtocol.parseFileListPage([0x01, 0x00, 0x00, 0x3C, 0x08, 0x52, 0x45])
        XCTAssertTrue(cut.truncated)
    }

    func testParseDeviceInfo() {
        let payload: [UInt8] = [0x00, 0x01, 0x00, 0x3F, 0x00, 0x02, 0x04] + Array("v19.29.26224/60802528".utf8)
        let info = CardProtocol.parseDeviceInfo(payload)
        XCTAssertNotNil(info)
        XCTAssertEqual(info?.battery, 63)
        XCTAssertEqual(info?.isCharging, false)
        XCTAssertEqual(info?.usbOn, true)
        XCTAssertEqual(info?.version, "v19.29.26")
        XCTAssertNil(CardProtocol.parseDeviceInfo([0x00, 0x01]))
    }

    func testChargingFlag() {
        let charging = CardProtocol.parseDeviceInfo([0x00, 0x00, 0x00, 0x50, 0x01, 0x00, 0x00])
        XCTAssertEqual(charging?.isCharging, true)
        let off = CardProtocol.parseDeviceInfo([0x00, 0x00, 0x00, 0x50, 0x02, 0x00, 0x00])
        XCTAssertEqual(off?.isCharging, false)
    }

    func testDecodeManufacturer() {
        let adv = CardProtocol.decodeManufacturer(Array("SZDJiangRP300000T0000001Y".utf8))
        XCTAssertEqual(adv?.clientId, "SZDJiang")
        XCTAssertEqual(adv?.serial, "RP300000T0000001")
        XCTAssertEqual(adv?.known, true)

        let other = CardProtocol.decodeManufacturer(Array("ARP300000A00\r\n".utf8))
        XCTAssertEqual(other?.known, false)

        let rebranded = CardProtocol.decodeManufacturer(Array("Kx7Q2mPaRP300000T0099999".utf8))
        XCTAssertEqual(rebranded?.clientId, "Kx7Q2mPa")
        XCTAssertEqual(rebranded?.known, true)

        let shortSerial = CardProtocol.decodeManufacturer(Array("Kx7Q2mPaRP30".utf8))
        XCTAssertEqual(shortSerial?.known, false)

        XCTAssertNil(CardProtocol.decodeManufacturer([0xFF, 0xFE, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06]))
        XCTAssertNil(CardProtocol.decodeManufacturer([0x41, 0x42]))
    }

    func testButtonFrame() {
        let text = Array("150,BUTTON,1,2".utf8)
        let frame: [UInt8] = [0xFF, 0xAA, UInt8(text.count), 0x00] + text
        XCTAssertEqual(CardProtocol.parseButtonFrame(frame), "150,BUTTON,1,2")
        XCTAssertNil(CardProtocol.parseButtonFrame([0x03, 0x00]))
    }

    func testFormatDuration() {
        XCTAssertEqual(CardProtocol.formatDuration(906), "15:06")
    }

    func testDeviceRtcEpochShiftsToLocalWallClock() {
        // 2026-12-01 16:06:33 UTC; Sofia is UTC+2 in December, the firmware renders UTC+8.
        let now = Date(timeIntervalSince1970: 1_796_141_193)
        let sofia = TimeZone(identifier: "Europe/Sofia")!
        XCTAssertEqual(CardProtocol.deviceRtcEpoch(now: now, timeZone: sofia), 1_796_141_193 + 7200 - 28800)
        XCTAssertEqual(CardProtocol.deviceRtcEpoch(now: now, timeZone: TimeZone(identifier: "Asia/Shanghai")!), 1_796_141_193)
        XCTAssertEqual(CardProtocol.deviceRtcEpoch(now: Date(timeIntervalSince1970: 100), timeZone: sofia), 0)
    }
}
