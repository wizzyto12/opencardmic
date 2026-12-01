import XCTest
@testable import OpenCardMic

final class LogicTests: XCTestCase {
    private func config(_ result: Result<ServerConfig, SetupURIError>) -> ServerConfig? {
        if case .success(let c) = result { return c }
        return nil
    }

    private func failure(_ result: Result<ServerConfig, SetupURIError>) -> SetupURIError? {
        if case .failure(let e) = result { return e }
        return nil
    }

    private func enc(_ s: String) -> String {
        return s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s
    }

    // MARK: setup URI

    func testSetupURIValid() {
        let uri = "opencardmic://setup?url=\(enc("http://100.64.0.10:8791"))&token=abc123&name=PC"
        let c = config(SetupURI.parse(uri))
        XCTAssertEqual(c?.url, "http://100.64.0.10:8791")
        XCTAssertEqual(c?.token, "abc123")
        XCTAssertEqual(c?.name, "PC")
    }

    func testSetupURIMissingToken() {
        let uri = "opencardmic://setup?url=\(enc("https://example.com"))&name=PC"
        XCTAssertEqual(failure(SetupURI.parse(uri)), .missingToken)
        let empty = "opencardmic://setup?url=\(enc("https://example.com"))&token="
        XCTAssertEqual(failure(SetupURI.parse(empty)), .missingToken)
    }

    func testSetupURIBadScheme() {
        let ftp = "opencardmic://setup?url=\(enc("ftp://example.com"))&token=abc"
        XCTAssertEqual(failure(SetupURI.parse(ftp)), .invalidURL)
        let wrong = "https://setup?url=\(enc("http://example.com"))&token=abc"
        XCTAssertEqual(failure(SetupURI.parse(wrong)), .notSetupURI)
        let wrongHost = "opencardmic://other?url=\(enc("http://example.com"))&token=abc"
        XCTAssertEqual(failure(SetupURI.parse(wrongHost)), .notSetupURI)
        let noURL = "opencardmic://setup?token=abc"
        XCTAssertEqual(failure(SetupURI.parse(noURL)), .invalidURL)
    }

    func testSetupURIEncodedValues() {
        let name = "Мартин PC & Co"
        let uri = "opencardmic://setup?url=\(enc("https://host.example:8443/base/"))&token=\(enc("a+b/c=d"))&name=\(enc(name))"
        let c = config(SetupURI.parse(uri))
        XCTAssertEqual(c?.url, "https://host.example:8443/base")
        XCTAssertEqual(c?.token, "a+b/c=d")
        XCTAssertEqual(c?.name, name)
    }

    func testSetupURINameDefaultsToHost() {
        let uri = "opencardmic://setup?url=\(enc("http://192.168.1.5:8791"))&token=t"
        XCTAssertEqual(config(SetupURI.parse(uri))?.name, "192.168.1.5")
    }

    // MARK: recording date

    func testRecordingDateParsing() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 7200)!
        let date = RecordingName.date(from: "20261028_220510.asr", calendar: cal)
        XCTAssertNotNil(date)
        if let d = date {
            let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)
            XCTAssertEqual(c.year, 2026)
            XCTAssertEqual(c.month, 10)
            XCTAssertEqual(c.day, 28)
            XCTAssertEqual(c.hour, 22)
            XCTAssertEqual(c.minute, 5)
            XCTAssertEqual(c.second, 10)
            XCTAssertEqual(d.timeIntervalSince1970, 1793217910, accuracy: 0.5)
        }
        XCTAssertNotNil(RecordingName.date(from: "20261028_220510", calendar: cal))
    }

    func testRecordingDateRejectsMalformed() {
        let cal = Calendar(identifier: .gregorian)
        XCTAssertNil(RecordingName.date(from: "garbage.asr", calendar: cal))
        XCTAssertNil(RecordingName.date(from: "20261340_220510.asr", calendar: cal))
        XCTAssertNil(RecordingName.date(from: "20261028_256010.asr", calendar: cal))
        XCTAssertNil(RecordingName.date(from: "20261028-220510.asr", calendar: cal))
        XCTAssertNil(RecordingName.date(from: "+0261028_220510.asr", calendar: cal))
    }

    // MARK: paired card

    func testPairedCardCodableRoundTrip() throws {
        let card = PairedCard(serial: "RP301010B0017479",
                              name: "AI Note-ACC4",
                              peripheralUUID: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!)
        let data = try JSONEncoder().encode([card])
        let back = try JSONDecoder().decode([PairedCard].self, from: data)
        XCTAssertEqual(back, [card])
        XCTAssertEqual(back.first?.id, "RP301010B0017479")
    }

    // MARK: serial matching

    private let uuidA = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    private let uuidB = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!

    private func paired() -> PairedCard {
        return PairedCard(serial: "RP301010B0017479", name: "AI Note-ACC4", peripheralUUID: uuidA)
    }

    func testNormalizeSerial() {
        XCTAssertEqual(CardMatcher.normalizeSerial("RP301010B0017479"), "RP301010B0017479")
        XCTAssertEqual(CardMatcher.normalizeSerial("RP301010B0017479\u{0}\u{0}"), "RP301010B0017479")
        XCTAssertEqual(CardMatcher.normalizeSerial("  AB12 \r\n"), "AB12")
        XCTAssertNil(CardMatcher.normalizeSerial(""))
        XCTAssertNil(CardMatcher.normalizeSerial("\u{0}\u{0}  "))
        XCTAssertNil(CardMatcher.normalizeSerial(nil))
        XCTAssertNil(CardMatcher.normalizeSerial("AB/../CD"))
    }

    func testMatchExactSerial() {
        XCTAssertEqual(CardMatcher.decide(advertSerial: "RP301010B0017479", advertID: uuidA, paired: paired()), .exact)
        XCTAssertEqual(CardMatcher.decide(advertSerial: "RP301010B0017479\u{0}", advertID: uuidA, paired: paired()), .exact)
    }

    func testMatchSerialWithNewUUIDRefreshes() {
        XCTAssertEqual(CardMatcher.decide(advertSerial: "RP301010B0017479", advertID: uuidB, paired: paired()), .exactNewUUID)
    }

    func testConflictingSerialNeverMatchesEvenWithSameUUID() {
        XCTAssertEqual(CardMatcher.decide(advertSerial: "RP999999Z9999999", advertID: uuidA, paired: paired()), .noMatch)
        XCTAssertEqual(CardMatcher.decide(advertSerial: "RP999999Z9999999", advertID: uuidB, paired: paired()), .noMatch)
    }

    func testUUIDFallbackOnlyWithoutUsableSerial() {
        XCTAssertEqual(CardMatcher.decide(advertSerial: nil, advertID: uuidA, paired: paired()), .uuidFallback)
        XCTAssertEqual(CardMatcher.decide(advertSerial: "", advertID: uuidA, paired: paired()), .uuidFallback)
        XCTAssertEqual(CardMatcher.decide(advertSerial: nil, advertID: uuidB, paired: paired()), .noMatch)
    }

    func testNoFuzzySerialMatch() {
        XCTAssertEqual(CardMatcher.decide(advertSerial: "B0017479", advertID: uuidB, paired: paired()), .noMatch)
        XCTAssertEqual(CardMatcher.decide(advertSerial: "rp301010b0017479", advertID: uuidB, paired: paired()), .noMatch)
    }

    // MARK: speed / ETA

    func testTransferRateConstantSpeed() {
        var r = TransferRate()
        for i in 0...10 {
            r.add(bytes: i * 1000, at: Double(i))
        }
        XCTAssertEqual(r.bytesPerSecond, 1000, accuracy: 1)
        XCTAssertEqual(r.eta(remaining: 5000) ?? -1, 5, accuracy: 0.01)
    }

    func testTransferRateUsesRecentWindow() {
        var r = TransferRate()
        var bytes = 0
        for i in 0...10 {
            r.add(bytes: bytes, at: Double(i))
            bytes += i < 5 ? 10000 : 1000
        }
        XCTAssertEqual(r.bytesPerSecond, 1000, accuracy: 1)
    }

    func testTransferRateNoDataAndStall() {
        var r = TransferRate()
        XCTAssertEqual(r.bytesPerSecond, 0)
        XCTAssertNil(r.eta(remaining: 100))
        r.add(bytes: 0, at: 0)
        r.add(bytes: 0, at: 2)
        XCTAssertEqual(r.bytesPerSecond, 0)
        XCTAssertNil(r.eta(remaining: 100))
        r.reset()
        XCTAssertEqual(r.bytesPerSecond, 0)
    }

    func testTransferRateManyTinySamplesStayBounded() {
        var r = TransferRate()
        var t = 0.0
        var bytes = 0
        for _ in 0..<2000 {
            r.add(bytes: bytes, at: t)
            t += 0.005
            bytes += 5
        }
        XCTAssertEqual(r.bytesPerSecond, 1000, accuracy: 20)
    }

    func testTransferProgressFraction() {
        let p = TransferProgress(fileName: "a", receivedBytes: 50, totalBytes: 200, bytesPerSecond: 0,
                                 etaSeconds: nil, fileIndex: 1, fileCount: 1)
        XCTAssertEqual(p.fraction, 0.25, accuracy: 0.0001)
    }
}
