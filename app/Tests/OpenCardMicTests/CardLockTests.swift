import XCTest
@testable import OpenCardMic

private func hexBytes(_ s: String) -> [UInt8] {
    var out = [UInt8]()
    var i = s.startIndex
    while i < s.endIndex {
        let j = s.index(i, offsetBy: 2)
        out.append(UInt8(s[i..<j], radix: 16)!)
        i = j
    }
    return out
}

private final class MemoryKeyStore: CardKeyStore {
    var key: [UInt8]?
    var saves = 0
    init(_ key: [UInt8]? = nil) { self.key = key }
    func loadKey() -> [UInt8]? { key }
    func saveKey(_ key: [UInt8]) -> Bool { saves += 1; self.key = key; return true }
}

/// Plays the firmware: boots locked with no key; while locked only E1, A1/A3, A4-A7 and F6/E6 answer, every
/// other write "succeeds" and produces no notification.
private final class FakeCard: CardLockTransport {
    var locked = true
    var ramKey: [UInt8]?
    var nonce: UInt32 = 7
    var sent: [[UInt8]] = []
    var dropProvisionReply = false
    var noA3 = false

    func restart() { locked = true; ramKey = nil }

    func exchange(_ frame: [UInt8], reply: UInt8, timeout: Double) async throws -> [UInt8]? {
        sent.append(frame)
        let op = frame[0]
        switch op {
        case 0xE1: return [90]
        case 0xA3:
            if noA3 { return nil }
            return [2, locked ? 0x01 : 0x00] + [UInt8](repeating: 0, count: 17)
        case 0xA6:
            nonce += 1
            return CardLock.encodeLE32(nonce)
        case 0xA5:
            ramKey = Array(frame.dropFirst())
            locked = false
            return dropProvisionReply ? nil : [0x01]
        case 0xA7:
            guard let k = ramKey else { return [0x00] }
            let ok = Array(frame.dropFirst()) == CardLock.authMAC(key: k, nonce: CardLock.encodeLE32(nonce))
            if ok { locked = false }
            return [ok ? 0x01 : 0x00]
        default:
            return locked ? nil : [0x00]
        }
    }
}

final class CardLockTests: XCTestCase {
    func testHMACRFC4231Vector() {
        let mac = CardLock.portableHMACSHA256(key: Array("Jefe".utf8), message: Array("what do ya want for nothing?".utf8))
        XCTAssertEqual(mac, hexBytes("5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"))
    }

    func testAuthMACKnownKeyAndNonce() {
        let key = (0..<32).map { UInt8($0) }
        let nonce = CardLock.encodeLE32(0x01020304)
        XCTAssertEqual(CardLock.authMAC(key: key, nonce: nonce),
                       hexBytes("5cbed6fd2deeb64c6dc1cf055bf1f9505c6d280ddfcd06e507ee5feefa73bb66"))
        XCTAssertEqual(CardLock.authMAC(key: [UInt8](repeating: 0xAA, count: 32), nonce: CardLock.encodeLE32(0xDEADBEEF)),
                       hexBytes("fcb554c5c6d0f433c4462848dc6bf8bb8b9a6babdf5dd9ede2bc14fe346369f4"))
    }

    func testNonceEncodingIsLittleEndian() {
        XCTAssertEqual(CardLock.encodeLE32(0x01020304), [0x04, 0x03, 0x02, 0x01])
        XCTAssertEqual(CardLock.encodeLE32(1), [1, 0, 0, 0])
        XCTAssertEqual(CardLock.decodeLE32([0x04, 0x03, 0x02, 0x01]), 0x01020304)
        XCTAssertNil(CardLock.decodeLE32([1, 2, 3]))
        XCTAssertNil(CardLock.parseNonce([1, 2, 3]))
    }

    func testFramesAndAllowlist() throws {
        let key = [UInt8](repeating: 1, count: 32)
        XCTAssertEqual(CardLock.encodeProvision(key: key).count, 33)
        XCTAssertThrowsError(try CardProtocol.validate(CardLock.encodeProvision(key: key)))
        XCTAssertNoThrow(try CardProtocol.validate(CardLock.encodeProvision(key: key), scope: .lock))
        XCTAssertNoThrow(try CardProtocol.validate(CardLock.encodeChallenge(), scope: .lock))
        XCTAssertNoThrow(try CardProtocol.validate(CardLock.encodeAuth(mac: key), scope: .lock))
        XCTAssertThrowsError(try CardProtocol.validate([0xA5, 1, 2], scope: .lock))
        XCTAssertThrowsError(try CardProtocol.validate([0xA7], scope: .lock))
        XCTAssertNoThrow(try CardProtocol.validate(CardLock.encodeDiagnostics()))
    }

    func testDiagnosticsParse() {
        var p: [UInt8] = [2, 0x03, 5]
        p += CardLock.encodeLE32(10) + CardLock.encodeLE32(20) + CardLock.encodeLE32(30) + CardLock.encodeLE32(40)
        let d = CardLockDiagnostics.parse(p)
        XCTAssertEqual(d, CardLockDiagnostics(version: 2, locked: true, provisioned: true, blockedRun: 5,
                                              allowed: 10, wouldBlock: 20, total: 30, dropped: 40))
        XCTAssertNil(CardLockDiagnostics.parse([1, 2, 3]))
    }

    func testFirstUseNeedsPairingThenPairs() async throws {
        let card = FakeCard()
        let store = MemoryKeyStore()
        let u = CardUnlocker(transport: card, store: store)
        // Locked card: A3 locked=1 with no key leaves the answer at needsPairing and never pairs by itself.
        let first = try await u.unlock(allowPairing: false)
        XCTAssertEqual(first, .needsPairing)
        XCTAssertNil(store.key)
        XCTAssertEqual(store.saves, 0)
        XCTAssertFalse(card.sent.contains { $0[0] == 0xA5 })

        let second = try await u.unlock(allowPairing: true)
        XCTAssertEqual(second, .unlocked(.paired))
        XCTAssertEqual(store.key?.count, 32)
        XCTAssertEqual(card.ramKey, store.key)
        XCTAssertFalse(card.locked)
    }

    func testRestartedCardIsReprovisionedSilentlyWithSameKey() async throws {
        let card = FakeCard()
        let store = MemoryKeyStore()
        let u = CardUnlocker(transport: card, store: store)
        _ = try await u.unlock(allowPairing: true)
        let key = store.key

        card.restart()
        let r = try await u.unlock(allowPairing: false)
        XCTAssertEqual(r, .unlocked(.reprovisioned))
        XCTAssertEqual(store.key, key)
        XCTAssertEqual(card.ramKey, key)
        XCTAssertEqual(store.saves, 1)

        let again = try await u.unlock(allowPairing: false)
        // A3 now reports locked=0 (the card keeps its RAM key), so no auth round is needed.
        XCTAssertEqual(again, .unlocked(.notLocked))
    }

    func testSequenceOrderBatteryChallengeAuth() async throws {
        let card = FakeCard()
        let key = (0..<32).map { UInt8($0 + 1) }
        card.ramKey = key
        let u = CardUnlocker(transport: card, store: MemoryKeyStore(key))
        let r = try await u.unlock(allowPairing: false)
        XCTAssertEqual(r, .unlocked(.authenticated))
        XCTAssertEqual(card.sent.map { $0[0] }, [0xA3, 0xE1, 0xA6, 0xA7])
        XCTAssertEqual(Array(card.sent[3].dropFirst()), CardLock.authMAC(key: key, nonce: CardLock.encodeLE32(card.nonce)))
    }

    func testUnlockedCardWithoutKeyIsLeftAlone() async throws {
        let card = FakeCard()
        card.locked = false
        let store = MemoryKeyStore()
        let r = try await CardUnlocker(transport: card, store: store).unlock(allowPairing: true)
        XCTAssertEqual(r, .unlocked(.notLocked))
        XCTAssertNil(store.key)
    }

    func testSilentA3IsALegacyCardWithoutLock() async throws {
        let card = FakeCard()
        card.noA3 = true
        let store = MemoryKeyStore()
        let r = try await CardUnlocker(transport: card, store: store).unlock(allowPairing: true)
        XCTAssertEqual(r, .unlocked(.notLocked))
        XCTAssertNil(store.key)
        XCTAssertEqual(card.sent.map { $0[0] }, [0xA3])
    }

    func testLockedCardWithoutKeyDoesNotProbeWith0x24() async throws {
        let card = FakeCard()
        _ = try await CardUnlocker(transport: card, store: MemoryKeyStore()).unlock(allowPairing: false)
        XCTAssertFalse(card.sent.contains { $0[0] == 0x24 })
    }

    func testProvisionWithoutReplyFailsOnceWithoutRetryLoop() async throws {
        let card = FakeCard()
        card.dropProvisionReply = true
        let store = MemoryKeyStore()
        let r = try await CardUnlocker(transport: card, store: store).unlock(allowPairing: true)
        XCTAssertEqual(r, .provisionFailed)
        XCTAssertEqual(card.sent.filter { $0[0] == 0xA5 }.count, 1)
        XCTAssertNotNil(store.key)
    }

    func testRejectedKeyThatCannotBeReprovisionedIsDistinct() async throws {
        let card = FakeCard()
        card.dropProvisionReply = true
        let store = MemoryKeyStore([UInt8](repeating: 9, count: 32))
        let r = try await CardUnlocker(transport: card, store: store).unlock(allowPairing: false)
        XCTAssertEqual(r, .provisionFailed)
        XCTAssertEqual(card.sent.filter { $0[0] == 0xA5 }.count, 1)
    }

    func testSilentCardIsHandedToTheOldHandshakeNotReportedAsLocked() async throws {
        struct Silent: CardLockTransport {
            func exchange(_ frame: [UInt8], reply: UInt8, timeout: Double) async throws -> [UInt8]? { nil }
        }
        let r = try await CardUnlocker(transport: Silent(), store: MemoryKeyStore()).unlock(allowPairing: true)
        XCTAssertEqual(r, .unlocked(.notLocked))
    }

    func testLockFailureTextIsNotATimeout() {
        XCTAssertEqual(CardLockFailure(status: .needsPairing).errorDescription, "Device locked - tap to pair")
    }
}
