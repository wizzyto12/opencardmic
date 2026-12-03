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

/// Plays firmware s6a: boots locked with no key; while locked only A3, A5-A8 and E1 answer, every other write
/// "succeeds" and produces no notification. A5 only inside the pairing window, one A7 try per A6.
private final class FakeCard: CardLockTransport {
    var locked = true
    var ramKey: [UInt8]?
    var nonce: UInt32 = 7
    var nonceFresh = false
    var sent: [[UInt8]] = []
    var dropProvisionReply = false
    var noA3 = false
    var windowOpen = false
    var presses = 0
    /// Presses added per A8 poll; the window opens when 5 is reached.
    var pressesPerPoll = 0
    /// Exact A8 replies, in order, used before the press counter (the trace from a real device).
    var statusScript: [[UInt8]] = []
    var statusPayload: [UInt8] = [0, 0, 0, 0x21, 0, 2, 4] + Array("v19.29.26224/60802528".utf8)

    func restart() { locked = true; ramKey = nil; windowOpen = false; presses = 0 }

    func exchange(_ frame: [UInt8], reply: UInt8, timeout: Double) async throws -> [UInt8]? {
        sent.append(frame)
        let op = frame[0]
        switch op {
        case 0xA3:
            if noA3 { return nil }
            return [2, (locked ? 0x01 : 0x00) | (ramKey != nil ? 0x02 : 0x00)] + [UInt8](repeating: 0, count: 17)
        case 0xA8:
            if !statusScript.isEmpty {
                let reply = statusScript.removeFirst()
                if reply[1] != 0 { windowOpen = true }
                return reply
            }
            presses = min(5, presses + pressesPerPoll)
            if presses >= 5 { windowOpen = true }
            return [UInt8(presses), windowOpen ? 1 : 0]
        case 0xA6:
            nonce += 1
            nonceFresh = true
            return CardLock.encodeLE32(nonce)
        case 0xA5:
            guard windowOpen else { return [0x00] }
            ramKey = Array(frame.dropFirst())
            locked = false
            windowOpen = false
            return dropProvisionReply ? nil : [0x01]
        case 0xA7:
            guard let k = ramKey, nonceFresh else { return [0x00] }
            nonceFresh = false
            let ok = Array(frame.dropFirst()) == CardLock.authMAC(key: k, nonce: CardLock.encodeLE32(nonce))
            if ok { locked = false }
            return [ok ? 0x01 : 0x00]
        case 0xE1:
            return [90]
        case 0x0B, 0xE5, 0x24:
            guard !locked else { return nil }
            return op == 0x24 ? statusPayload : [0x00]
        default:
            return locked ? nil : [0x00]
        }
    }
}

private func unlocker(_ card: FakeCard, _ store: CardKeyStore, key: [UInt8]? = nil) -> CardUnlocker {
    var u = CardUnlocker(transport: card, store: store)
    u.pollInterval = 0
    u.sleep = { _ in }
    if let key = key { u.makeKey = { key } }
    return u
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

    func testPairStatusParse() throws {
        XCTAssertEqual(CardPairingState.parse([3, 0]), CardPairingState(presses: 3, windowOpen: false))
        XCTAssertEqual(CardPairingState.parse([5, 1]), CardPairingState(presses: 5, windowOpen: true))
        XCTAssertNil(CardPairingState.parse([1]))
        XCTAssertNoThrow(try CardProtocol.validate(CardLock.encodePairStatus()))
    }

    func testProvisionOutsideWindowIsRefused() async throws {
        let card = FakeCard()
        let r = try await card.exchange(CardLock.encodeProvision(key: [UInt8](repeating: 1, count: 32)), reply: 0xA5, timeout: 1)
        XCTAssertEqual(r, [0x00])
        XCTAssertTrue(card.locked)
        XCTAssertNil(card.ramKey)
    }

    func testFirstUseNeedsPairingAndSendsNothingElse() async throws {
        let card = FakeCard()
        let store = MemoryKeyStore()
        let r = try await unlocker(card, store).unlock()
        XCTAssertEqual(r, .needsPairing)
        XCTAssertEqual(card.sent.map { $0[0] }, [0xA3, 0xE1])
        XCTAssertEqual(store.saves, 0)
    }

    func testPairingHappyPathReportsProgress() async throws {
        let card = FakeCard()
        card.pressesPerPoll = 1
        let store = MemoryKeyStore()
        var seen: [CardPairingState] = []
        let r = try await unlocker(card, store).unlock(pairing: true, progress: { seen.append($0) })
        XCTAssertEqual(r, .unlocked(.paired))
        XCTAssertEqual(seen.map { $0.presses }, [1, 2, 3, 4, 5])
        XCTAssertEqual(seen.last?.windowOpen, true)
        XCTAssertEqual(store.key?.count, 32)
        XCTAssertEqual(card.ramKey, store.key)
        XCTAssertFalse(card.locked)
        XCTAssertEqual(card.sent.filter { $0[0] == 0xA5 }.count, 1)
        XCTAssertEqual(card.sent.last?.first, 0xA5)
    }

    func testPairingTimesOutWhenWindowNeverOpens() async throws {
        let card = FakeCard()
        let store = MemoryKeyStore()
        var u = unlocker(card, store)
        var t = Date(timeIntervalSince1970: 0)
        u.now = { t }
        u.sleep = { t = t.addingTimeInterval($0 + 10) }
        u.pollInterval = 0.5
        let r = try await u.unlock(pairing: true)
        XCTAssertEqual(r, .pairTimedOut)
        XCTAssertFalse(card.sent.contains { $0[0] == 0xA5 })
        XCTAssertNil(store.key)
    }

    func testRefusedA5ReturnsPairRejected() async throws {
        final class Refusing: CardLockTransport {
            let inner: FakeCard
            init(_ c: FakeCard) { inner = c }
            func exchange(_ frame: [UInt8], reply: UInt8, timeout: Double) async throws -> [UInt8]? {
                if frame[0] == 0xA5 { return [0x00] }
                return try await inner.exchange(frame, reply: reply, timeout: timeout)
            }
        }
        let card = FakeCard()
        card.windowOpen = true
        let r = try await CardUnlocker(transport: Refusing(card), store: MemoryKeyStore()).unlock(pairing: true)
        XCTAssertEqual(r, .pairRejected)
        XCTAssertTrue(card.locked)
    }

    func testEachPairingGeneratesANewKey() async throws {
        let card = FakeCard()
        card.pressesPerPoll = 5
        let store = MemoryKeyStore()
        var u = CardUnlocker(transport: card, store: store)
        u.pollInterval = 0
        u.sleep = { _ in }
        _ = try await u.unlock(pairing: true)
        let first = store.key
        card.restart()
        _ = try await u.unlock(pairing: true)
        XCTAssertEqual(store.saves, 2)
        XCTAssertNotNil(first)
        XCTAssertNotEqual(first, store.key)
        XCTAssertEqual(card.ramKey, store.key)
    }

    func testRestartedCardNeedsPairingWithoutSilentA5() async throws {
        let card = FakeCard()
        card.pressesPerPoll = 5
        let store = MemoryKeyStore()
        let u = unlocker(card, store)
        _ = try await u.unlock(pairing: true)
        let key = store.key

        card.restart()
        card.sent = []
        let r = try await u.unlock()
        XCTAssertEqual(r, .needsPairing)
        XCTAssertEqual(card.sent.map { $0[0] }, [0xA3, 0xE1, 0xA6, 0xA7])
        XCTAssertEqual(store.key, key)
        XCTAssertEqual(store.saves, 1)
        XCTAssertTrue(card.locked)
    }

    /// The real-device trace: A8 02 00, 03 00, 04 00, 00 01 (the window opens and the counter resets), A5 01.
    func testA8TraceFromTheDeviceMapsToTwoThreeFourFiveThenProvisioningThenSuccess() async throws {
        let card = FakeCard()
        card.statusScript = [[2, 0], [3, 0], [4, 0], [0, 1]]
        var phase = PairingPhase.waiting(presses: nil)
        var dots: [Int] = []
        var phases: [PairingPhase] = []
        let r = try await unlocker(card, MemoryKeyStore()).unlock(pairing: true, progress: {
            phase = PairingFlow.advance(phase, with: $0)
            phases.append(phase)
            dots.append(PairingFlow.filledDots(phase))
        })
        XCTAssertEqual(r, .unlocked(.paired))
        XCTAssertEqual(dots, [2, 3, 4, 5])
        XCTAssertEqual(phases, [.waiting(presses: 2), .waiting(presses: 3), .waiting(presses: 4), .authenticating])
        XCTAssertEqual(PairingFlow.filledDots(.success), 5)
        XCTAssertEqual(PairingFlow.advance(.authenticating, with: CardPairingState(presses: 0, windowOpen: false)), .authenticating,
                       "once the window opened a later report can't take the dots back")
        XCTAssertEqual(card.sent.map { $0[0] }.suffix(2), [0xA8, 0xA5])
    }

    /// The double pairing seen on the phone: after A5 and a first sync the app reconnected with a stale pairing request,
    /// A3 said locked+provisioned, and it went back to A8/A5.
    func testReconnectAfterAPairingWithAStalePairingRequestAuthenticatesWithTheSavedKey() async throws {
        let card = FakeCard()
        card.statusScript = [[2, 0], [3, 0], [4, 0], [0, 1]]
        let store = MemoryKeyStore()
        let u = unlocker(card, store)
        let first = try await u.unlock(pairing: true)
        XCTAssertEqual(first, .unlocked(.paired))
        XCTAssertEqual(store.saves, 1)
        let key = store.key

        card.locked = true
        card.sent = []
        let again = try await u.unlock(pairing: true)
        XCTAssertEqual(again, .unlocked(.authenticated))
        XCTAssertEqual(card.sent.map { $0[0] }, [0xA3, 0xE1, 0xA6, 0xA7], "A6/A7 only: no A8, no A5")
        XCTAssertEqual(store.saves, 1, "one key saved in total")
        XCTAssertEqual(store.key, key)
    }

    func testPairingIsEnteredOnlyAfterTheStoredKeyWasRefusedForCertain() async throws {
        let card = FakeCard()
        card.ramKey = (0..<32).map { UInt8($0 + 80) }
        card.pressesPerPoll = 5
        let store = MemoryKeyStore((0..<32).map { UInt8($0 + 1) })
        let r = try await unlocker(card, store).unlock(pairing: true)
        XCTAssertEqual(r, .unlocked(.paired))
        XCTAssertEqual(card.sent.map { $0[0] }.prefix(4), [0xA3, 0xE1, 0xA6, 0xA7])
        XCTAssertTrue(card.sent.contains { $0[0] == 0xA8 })
        XCTAssertEqual(card.sent.last?.first, 0xA5)
    }

    func testPairingWithALostLinkDuringAuthIsNotTurnedIntoANewPairing() async throws {
        final class DropsA7: CardLockTransport {
            let inner: FakeCard
            init(_ c: FakeCard) { inner = c }
            func exchange(_ frame: [UInt8], reply: UInt8, timeout: Double) async throws -> [UInt8]? {
                let r = try await inner.exchange(frame, reply: reply, timeout: timeout)
                return frame[0] == 0xA7 ? nil : r
            }
        }
        let card = FakeCard()
        card.ramKey = (0..<32).map { UInt8($0 + 7) }
        let r = try await CardUnlocker(transport: DropsA7(card), store: MemoryKeyStore(card.ramKey)).unlock(pairing: true)
        XCTAssertEqual(r, .noResponse)
        XCTAssertFalse(card.sent.contains { $0[0] == 0xA5 || $0[0] == 0xA8 })
    }

    func testARefusedA5KeepsTheOldKey() async throws {
        final class Refusing: CardLockTransport {
            let inner: FakeCard
            init(_ c: FakeCard) { inner = c }
            func exchange(_ frame: [UInt8], reply: UInt8, timeout: Double) async throws -> [UInt8]? {
                if frame[0] == 0xA5 { return [0x00] }
                return try await inner.exchange(frame, reply: reply, timeout: timeout)
            }
        }
        let card = FakeCard()
        card.windowOpen = true
        let old = (0..<32).map { UInt8($0 + 3) }
        let store = MemoryKeyStore(old)
        let r = try await CardUnlocker(transport: Refusing(card), store: store).unlock(pairing: true)
        XCTAssertEqual(r, .pairRejected)
        XCTAssertEqual(store.key, old, "the refusal means the card took nothing: the old key stays")
    }

    func testSequenceIsA3ChallengeAuthWithOneA7PerA6() async throws {
        let card = FakeCard()
        let key = (0..<32).map { UInt8($0 + 1) }
        card.ramKey = key
        let r = try await unlocker(card, MemoryKeyStore(key)).unlock()
        XCTAssertEqual(r, .unlocked(.authenticated))
        XCTAssertEqual(card.sent.map { $0[0] }, [0xA3, 0xE1, 0xA6, 0xA7])
        XCTAssertEqual(Array(card.sent[3].dropFirst()), CardLock.authMAC(key: key, nonce: CardLock.encodeLE32(card.nonce)))
    }

    func testUnlockedCardWithoutKeyIsLeftAlone() async throws {
        let card = FakeCard()
        card.locked = false
        let store = MemoryKeyStore()
        let r = try await unlocker(card, store).unlock()
        XCTAssertEqual(r, .unlocked(.notLocked))
        XCTAssertNil(store.key)
        XCTAssertEqual(card.sent.map { $0[0] }, [0xA3, 0xE1])
    }

    func testSilentA3WithAnswered24IsALegacyCardWithoutLock() async throws {
        let card = FakeCard()
        card.noA3 = true
        card.locked = false
        let store = MemoryKeyStore()
        let r = try await unlocker(card, store).unlock()
        XCTAssertEqual(r, .unlocked(.notLocked))
        XCTAssertNil(store.key)
        XCTAssertEqual(card.sent.map { $0[0] }, [0xA3, 0xA3, 0xA3, 0x0B, 0xE5, 0x24], "A3 asked three times, then bind and clock, then 24")
    }

    func testTotallySilentCardIsNoResponseNotLockedAndNotStock() async throws {
        struct Silent: CardLockTransport {
            func exchange(_ frame: [UInt8], reply: UInt8, timeout: Double) async throws -> [UInt8]? { nil }
        }
        let r = try await CardUnlocker(transport: Silent(), store: MemoryKeyStore()).unlock(pairing: true)
        XCTAssertEqual(r, .noResponse)
    }

    func testLockFailureTextIsNotATimeout() {
        XCTAssertEqual(CardLockFailure(status: .needsPairing).errorDescription, "Device locked")
        XCTAssertEqual(CardLockFailure(status: .pairTimedOut).errorDescription, CardLockStatus.pairTimedOutMessage)
    }

    // MARK: connect order

    private func handshake(_ card: FakeCard, _ store: CardKeyStore, pairing: Bool = false) -> ConnectHandshake {
        var u = unlocker(card, store)
        u.pollInterval = 0
        return ConnectHandshake(
            unlock: { try await u.unlock(pairing: pairing) },
            bind: { try await card.exchange([0x0B, 0x01], reply: 0x0B, timeout: 1) != nil },
            setClock: { _ = try await card.exchange([0xE5, 0, 0, 0, 0], reply: 0xE5, timeout: 1) },
            readInfo: {
                guard let p = try await card.exchange([0x24], reply: 0x24, timeout: 3) else { return nil }
                return CardProtocol.parseDeviceInfo(p)
            })
    }

    func testLockedCardWithStoredKeyGetsThroughConnectAndHandshake() async throws {
        let card = FakeCard()
        let key = (0..<32).map { UInt8($0 + 1) }
        card.ramKey = key
        let result = try await handshake(card, MemoryKeyStore(key)).run()
        guard case .ready(let info) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(info.version, "v19.29.26")
        // A3 and the unlock come before the first 0B/E5/24.
        let ops = card.sent.map { $0[0] }
        XCTAssertEqual(ops, [0xA3, 0xE1, 0xA6, 0xA7, 0x0B, 0xE5, 0x24])
    }

    func testLockedCardWithoutKeyEndsInNeedsPairingNotHandshakeTimeout() async throws {
        let card = FakeCard()
        let result = try await handshake(card, MemoryKeyStore()).run()
        guard case .locked(let outcome) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(outcome, .needsPairing)
        XCTAssertFalse(card.sent.contains { [0x0B, 0xE5, 0x24].contains($0[0]) })
    }

    func testRestartedCardAfterFirmwareInstallNeedsPairingThenHandshakeWorks() async throws {
        let card = FakeCard()
        card.pressesPerPoll = 5
        let store = MemoryKeyStore((0..<32).map { UInt8($0) })
        let first = try await handshake(card, store).run()
        guard case .locked(.needsPairing) = first else { return XCTFail("\(first)") }
        let paired = try await handshake(card, store, pairing: true).run()
        guard case .ready = paired else { return XCTFail("\(paired)") }
    }

    func testLegacyCardGoesStraightToTheOldHandshake() async throws {
        let card = FakeCard()
        card.noA3 = true
        card.locked = false
        let result = try await handshake(card, MemoryKeyStore()).run()
        guard case .ready = result else { return XCTFail("\(result)") }
        XCTAssertEqual(card.sent.map { $0[0] }, [0xA3, 0xA3, 0xA3, 0x0B, 0xE5, 0x24, 0x0B, 0xE5, 0x24])
    }

    func testNeedsPairingAfterFirmwareRestartIsNotAFailure() {
        XCTAssertTrue(FirmwareNeedsPairing.isNeedsPairing(CardLockFailure(status: .needsPairing)))
        XCTAssertTrue(FirmwareNeedsPairing.isNeedsPairing(FirmwareNeedsPairing()))
        XCTAssertFalse(FirmwareNeedsPairing.isNeedsPairing(CardLockFailure(status: .pairTimedOut)))
        XCTAssertFalse(FirmwareNeedsPairing.isNeedsPairing(SyncFailure("The device didn't come back")))
        // The pending record survives the run, and a later version check resolves it.
        XCTAssertTrue(PendingInstallResolver.keepsRecordAfterRun(succeeded: false, phase: .restarting))
        let v = FirmwareVersion("v19.29.27")!
        let p = PendingInstall(releaseId: "r", toVersion: v, serial: "S", phase: .restarting, startedAt: Date())
        XCTAssertEqual(PendingInstallResolver.resolve(p, serial: "S", deviceVersion: v, now: Date()), .updated(v))
    }

    /// Martin's phone: the install worked, the device restarted into s6a (locked, no key) and the app showed "update"
    /// again from the stale cached version. Plays the whole path against the fake s6a card.
    func testInstallRestartLockedPairThenReadNewVersionResolvesPendingInstall() async throws {
        let card = FakeCard()
        card.ramKey = (0..<32).map { UInt8($0 + 1) }
        let store = MemoryKeyStore(card.ramKey)
        let serial = "S1"
        let old = FirmwareVersion("v19.29.26")!, new = FirmwareVersion("v99.29.13")!
        let release = FirmwareRelease(id: "r", model: "M", version: new, minSupported: old, parts: [])

        // Before the update: unlocked with the stored key, version read.
        let before = try await handshake(card, store).run()
        guard case .ready(let beforeInfo) = before else { return XCTFail("\(before)") }
        XCTAssertEqual(FirmwareVersion(beforeInfo.version ?? ""), old)
        var status = FirmwarePolicy.status(device: old, release: release, releaseServer: "s", currentServer: "s", lastCheckOK: true)
        XCTAssertEqual(status, .available(release))

        // E6 sent: the record is written, then the device restarts locked and without its RAM key.
        let started = Date()
        var pending: PendingInstall? = PendingInstall(releaseId: "r", toVersion: new, serial: serial, phase: .restarting,
                                                      startedAt: started, restartedAt: started)
        card.restart()
        card.statusPayload = [0, 0, 0, 0x21, 0, 2, 4] + Array("v99.29.13224/60802528".utf8)
        card.sent = []
        let reconnect = try await handshake(card, store).run()
        guard case .locked(.needsPairing) = reconnect else { return XCTFail("\(reconnect)") }
        // A locked card drops 0B/E5/24: nothing but the lock exchange was sent, so no version could have been read.
        XCTAssertEqual(card.sent.map { $0[0] }, [0xA3, 0xE1, 0xA6, 0xA7])

        // That outcome is "installed, pair to finish" and continues into pairing, not a failure and not "ready".
        XCTAssertTrue(FirmwareNeedsPairing.isNeedsPairing(CardLockFailure(status: .needsPairing)))
        XCTAssertTrue(FirmwareContinuation.isAwaitingPairing(pending: pending, serial: serial, now: started.addingTimeInterval(20)))
        XCTAssertFalse(FirmwareContinuation.failureIsSafe(pendingPhase: pending?.phase))

        // The stale 19.29.26 is never used: unknown while locked, so no "update available" of any kind.
        let trusted = FirmwareVersionTrust.trusted(cached: old, lock: .needsPairing, pending: pending, serial: serial)
        XCTAssertNil(trusted)
        status = FirmwarePolicy.status(device: trusted, release: release, releaseServer: "s", currentServer: "s", lastCheckOK: true)
        XCTAssertEqual(status, .unknown)
        XCTAssertNil(FirmwarePolicy.notice(status))
        XCTAssertFalse(FirmwarePolicy.syncPaused(status))
        XCTAssertNil(FirmwareVersionTrust.trusted(cached: old, lock: .unlocked, pending: pending, serial: serial),
                     "even unlocked, the pre-update version stays unknown until it is read back")

        // Pairing: the sheet's dots follow the device's press count, then the new key is accepted.
        card.pressesPerPoll = 1
        var seen: [CardPairingState] = []
        var u = unlocker(card, store)
        let outcome = try await u.unlock(pairing: true, progress: { seen.append($0) })
        XCTAssertEqual(outcome, .unlocked(.paired))
        XCTAssertEqual(seen.map { $0.presses }, [1, 2, 3, 4, 5])
        XCTAssertEqual(seen.map { PairingFlow.phase(forStatus: $0) },
                       [.waiting(presses: 1), .waiting(presses: 2), .waiting(presses: 3), .waiting(presses: 4), .authenticating])

        // After pairing: 24 is read, shows 99.29.13, the pending install resolves to updated and is cleared.
        let paired = try await handshake(card, store).run()
        guard case .ready(let info) = paired else { return XCTFail("\(paired)") }
        let read = FirmwareVersion(info.version ?? "")
        XCTAssertEqual(read, new)
        let p = try XCTUnwrap(pending)
        let verdict = PendingInstallResolver.resolve(p, serial: serial, deviceVersion: read, now: started.addingTimeInterval(60))
        XCTAssertEqual(verdict, .updated(new))
        pending = PendingInstallResolver.afterOutcome(p, try XCTUnwrap(verdict))
        XCTAssertNil(pending, "the pending install is cleared")
        let after = FirmwareVersionTrust.trusted(cached: new, lock: .unlocked, pending: pending, serial: serial)
        XCTAssertEqual(after, new)
        XCTAssertEqual(FirmwarePolicy.status(device: after, release: release, releaseServer: "s", currentServer: "s", lastCheckOK: true),
                       .upToDate)
    }

    // MARK: single ingest point (regression for "update offered again after a successful install")

    private func deviceInfo(version: String?) -> DeviceInfo {
        return DeviceInfo(wifiOn: false, usbOn: false, recState: 0, battery: 90, charging: 0, tailText: "", version: version)
    }

    func testReadLandsInMetaBeforeThePendingInstallIsResolved() {
        let old = FirmwareVersion("19.29.26")!, new = FirmwareVersion("99.29.13")!
        let release = FirmwareRelease(id: "r", model: "M", version: new, minSupported: old, parts: [])
        let now = Date()
        let pending = PendingInstall(releaseId: "r", toVersion: new, serial: "S1", phase: .restarting, startedAt: now, restartedAt: now)
        var meta = CardMeta(); meta.firmware = "v19.29.26"; meta.cleanupDeleted = 4; meta.battery = 80
        let r = FirmwareFlow.ingestRead(meta: meta, info: deviceInfo(version: "v99.29.13"), storage: nil, now: now,
                                        serial: "S1", pending: pending, resolve: true, lock: .unlocked,
                                        release: release, releaseServer: "s", currentServer: "s", lastCheckOK: true)
        XCTAssertEqual(r.meta.firmware, "v99.29.13", "the read version is stored")
        XCTAssertEqual(r.outcome, .updated(new))
        XCTAssertNil(r.pending, "resolved and cleared")
        XCTAssertEqual(r.status, .upToDate, "no 'update available' from the stale version")
        XCTAssertEqual(r.meta.cleanupDeleted, 4, "the cleanup counter survives a device read")

        // The old order (resolve first, merge never) is what produced the bug: the stale cached version is trusted again.
        let staleVersion = FirmwareVersionTrust.trusted(cached: old, lock: .unlocked, pending: nil, serial: "S1")
        XCTAssertEqual(FirmwarePolicy.status(device: staleVersion, release: release, releaseServer: "s", currentServer: "s",
                                             lastCheckOK: true), .available(release))
    }

    func testReplyWithoutVersionNeverErasesTheKnownVersion() {
        var meta = CardMeta(); meta.firmware = "v19.29.26"
        let merged = DeviceMetaIngest.merged(meta, info: deviceInfo(version: nil), storage: nil, now: Date())
        XCTAssertEqual(merged.firmware, "v19.29.26")
        XCTAssertEqual(merged.battery, 90)
    }

    func testPairedHandshakeReadFeedsTheIngestAndFinishesTheUpdate() async throws {
        let card = FakeCard()
        card.ramKey = (0..<32).map { UInt8($0 + 1) }
        let store = MemoryKeyStore(card.ramKey)
        let old = FirmwareVersion("19.29.26")!, new = FirmwareVersion("99.29.13")!
        let release = FirmwareRelease(id: "r", model: "M", version: new, minSupported: old, parts: [])
        let started = Date()
        let pending = PendingInstall(releaseId: "r", toVersion: new, serial: "S1", phase: .restarting, startedAt: started, restartedAt: started)
        var meta = CardMeta(); meta.firmware = "v19.29.26"
        card.restart()
        card.statusPayload = [0, 0, 0, 0x21, 0, 2, 4] + Array("v99.29.13224/60802528".utf8)
        card.pressesPerPoll = 5
        // the pairing handshake's own 24 read is what reaches the ingest
        let result = try await handshake(card, store, pairing: true).run()
        guard case .ready(let info) = result else { return XCTFail("\(result)") }
        let r = FirmwareFlow.ingestRead(meta: meta, info: info, storage: nil, now: started.addingTimeInterval(30), serial: "S1",
                                        pending: pending, resolve: true, lock: .unlocked, release: release,
                                        releaseServer: "s", currentServer: "s", lastCheckOK: true)
        XCTAssertEqual(r.status, .upToDate)
        XCTAssertEqual(r.meta.firmware, "v99.29.13")
    }

    // MARK: lock-capable devices, per-device keys

    private final class MemorySecrets: SecretStore {
        var items: [String: String] = [:]
        func read(account: String) -> String? { items[account] }
        func write(_ value: String, account: String) -> Bool { items[account] = value; return true }
        func delete(account: String) { items[account] = nil }
    }

    func testA3AnswerMarksTheDeviceLockCapable() async throws {
        let card = FakeCard()
        card.locked = false
        var learned: [LockKnowledge] = []
        var u = unlocker(card, MemoryKeyStore())
        u.onKnowledge = { learned.append($0) }
        let first = try await u.unlock()
        XCTAssertEqual(first, .unlocked(.notLocked))
        XCTAssertEqual(learned, [.lockCapable])
    }

    func testSilenceOnALockCapableDeviceIsNoResponseNeverStock() async throws {
        let slow = FakeCard()
        slow.noA3 = true
        var capable = unlocker(slow, MemoryKeyStore())
        capable.knowledge = .lockCapable
        let silent = try await capable.unlock()
        XCTAssertEqual(silent, .noResponse)
        XCTAssertEqual(slow.sent.map { $0[0] }, [0xA3, 0xA3, 0xA3], "A3 is asked again for a lost reply; no 24 probe, nothing else is sent")
    }

    func testUnknownDeviceIsStockOnlyWhen24AnswersButA3DoesNot() async throws {
        let plain = FakeCard(); plain.noA3 = true; plain.locked = false
        var learned: [LockKnowledge] = []
        var u = unlocker(plain, MemoryKeyStore())
        u.onKnowledge = { learned.append($0) }
        let r = try await u.unlock()
        XCTAssertEqual(r, .unlocked(.notLocked))
        XCTAssertEqual(learned, [.stock])

        // A locked lock-capable device whose A3 was slow: it drops 24 too, so it is NOT called stock.
        let lockedSlow = FakeCard(); lockedSlow.noA3 = true; lockedSlow.locked = true
        var u2 = unlocker(lockedSlow, MemoryKeyStore())
        var learned2: [LockKnowledge] = []
        u2.onKnowledge = { learned2.append($0) }
        let r2 = try await u2.unlock()
        XCTAssertEqual(r2, .noResponse)
        XCTAssertTrue(learned2.isEmpty, "nothing is remembered from silence")
    }

    /// A stock card whose clock is unset ignores every command, 24 included, until E5 arrives. It also ignores A3.
    private final class UnsetClockStockCard: CardLockTransport {
        var clockSet = false
        var sent: [[UInt8]] = []
        func exchange(_ frame: [UInt8], reply: UInt8, timeout: Double) async throws -> [UInt8]? {
            sent.append(frame)
            switch frame[0] {
            case 0xE5: clockSet = true; return nil
            case 0x24: return clockSet ? [0, 0, 0, 0x21, 0, 2, 4] + Array("v14.0.0".utf8) : nil
            default: return nil
            }
        }
    }

    func testStockCardWithUnsetClockAnswers24OnlyAfterTheClockIsSent() async throws {
        let card = UnsetClockStockCard()
        var learned: [LockKnowledge] = []
        var u = CardUnlocker(transport: card, store: MemoryKeyStore())
        u.onKnowledge = { learned.append($0) }
        let r = try await u.unlock()
        XCTAssertEqual(r, .unlocked(.notLocked), "recognised as a plain card, not 'can't reach'")
        XCTAssertEqual(learned, [.stock])
        XCTAssertEqual(card.sent.map { $0[0] }, [0xA3, 0xA3, 0xA3, 0x0B, 0xE5, 0x24], "bind and clock come before the 24 probe")
        XCTAssertEqual(card.sent[3], [0x0B, 0x01])
    }

    func testLockedDeviceDropsBindAndClockHarmlessly() async throws {
        let card = FakeCard(); card.noA3 = true; card.locked = true
        var u = unlocker(card, MemoryKeyStore())
        let r = try await u.unlock()
        XCTAssertEqual(r, .noResponse)
        XCTAssertFalse(card.sent.contains { $0[0] == 0xA5 }, "no key or pairing frame is ever sent from the probe")
    }

    func testKnownStockDeviceStillAsksA3SoAFirmwareUpgradeIsNoticed() async throws {
        let card = FakeCard(); card.locked = true      // now runs the lock firmware
        var u = unlocker(card, MemoryKeyStore())
        u.knowledge = .stock
        var learned: [LockKnowledge] = []
        u.onKnowledge = { learned.append($0) }
        let r = try await u.unlock()
        XCTAssertEqual(r, .needsPairing)
        XCTAssertEqual(learned, [.lockCapable])
        let plain = FakeCard(); plain.noA3 = true; plain.locked = false
        var u2 = unlocker(plain, MemoryKeyStore())
        u2.knowledge = .stock
        let r2 = try await u2.unlock()
        XCTAssertEqual(r2, .unlocked(.notLocked))
        XCTAssertEqual(plain.sent.map { $0[0] }, [0xA3, 0xA3, 0xA3], "known plain card: no 24 probe")
    }

    func testWaitsAreGenerousAndOtaCeilingsUnchanged() async throws {
        let card = FakeCard()
        let probe = SlowA3(card, answerOn: 1)
        var u = CardUnlocker(transport: probe, store: MemoryKeyStore())
        u.pollInterval = 0; u.sleep = { _ in }
        u.knowledge = .lockCapable
        _ = try await u.unlock()
        XCTAssertEqual(probe.timeouts.count, 1)
        XCTAssertEqual(ReplyRetry.slices(total: LinkTimeouts.a3LockCapable).reduce(0, +), 10, accuracy: 0.01, "the total stays 10 s, split over the attempts")
        let unknown = SlowA3(FakeCard(), answerOn: 1)
        var u2 = CardUnlocker(transport: unknown, store: MemoryKeyStore())
        u2.pollInterval = 0; u2.sleep = { _ in }
        _ = try await u2.unlock()
        XCTAssertEqual(unknown.timeouts.count, 1)
        XCTAssertEqual(ReplyRetry.slices(total: LinkTimeouts.a3Unknown).reduce(0, +), 5, accuracy: 0.01)
        XCTAssertEqual(CardUnlocker(transport: card, store: MemoryKeyStore()).replyTimeout, 10)
        XCTAssertGreaterThanOrEqual(LinkTimeouts.connect, 15)
        XCTAssertEqual(FirmwareApplyPolicy.window, 90)
        XCTAssertEqual(FirmwareApplyPolicy.reconnectWindow, 120)
    }

    func testSilentDeviceIsRetriedFor30SecondsThenReportedShort() {
        let silent = DeviceUnreachable()
        XCTAssertTrue(LinkRetry.shouldRetry(error: silent, elapsed: 0))
        XCTAssertTrue(LinkRetry.shouldRetry(error: silent, elapsed: 29))
        XCTAssertFalse(LinkRetry.shouldRetry(error: silent, elapsed: 30))
        XCTAssertFalse(LinkRetry.shouldRetry(error: CardLockFailure(status: .needsPairing), elapsed: 0), "a lock is not retried")
        XCTAssertFalse(LinkRetry.shouldRetry(error: SyncFailure("x"), elapsed: 0))
        XCTAssertEqual(DeviceUnreachable().errorDescription, "Can't reach the device")
    }

    func testTwoDevicesKeepSeparateKeys() async throws {
        let secrets = MemorySecrets()
        func store(_ serial: String) -> KeyStoreAdapter { KeyStoreAdapter(secrets: secrets, serial: serial) }
        let a = FakeCard(), b = FakeCard()
        a.pressesPerPoll = 5; b.pressesPerPoll = 5
        _ = try await unlocker(a, store("A")).unlock(pairing: true)
        _ = try await unlocker(b, store("B")).unlock(pairing: true)
        XCTAssertNotEqual(secrets.items[LockKeyAccount.account(serial: "A")], secrets.items[LockKeyAccount.account(serial: "B")])
        // Pairing B did not touch A: A still authenticates with its own key after a reconnect.
        a.locked = true
        a.nonceFresh = false
        let again = try await unlocker(a, store("A")).unlock()
        XCTAssertEqual(again, .unlocked(.authenticated))
    }

    func testLegacyKeyMovesToTheSelectedDeviceOnce() {
        let secrets = MemorySecrets()
        secrets.items[LockKeyAccount.legacy] = "aa"
        XCTAssertFalse(LockKeyMigration.migrate(store: secrets, selectedSerial: nil), "no selected device: left alone")
        XCTAssertNotNil(secrets.items[LockKeyAccount.legacy])
        XCTAssertTrue(LockKeyMigration.migrate(store: secrets, selectedSerial: "S1"))
        XCTAssertEqual(secrets.items[LockKeyAccount.account(serial: "S1")], "aa")
        XCTAssertNil(secrets.items[LockKeyAccount.legacy])
        XCTAssertFalse(LockKeyMigration.migrate(store: secrets, selectedSerial: "S2"), "migrated once")
        secrets.items[LockKeyAccount.legacy] = "bb"
        XCTAssertTrue(LockKeyMigration.migrate(store: secrets, selectedSerial: "S1"))
        XCTAssertEqual(secrets.items[LockKeyAccount.account(serial: "S1")], "aa", "an existing per-device key is never overwritten")
    }

    func testUnknownLockIsNotLockedAndANewLockedDevicePresentsPairing() {
        XCTAssertFalse(CardLockStatus.unknown.isLocked)
        XCTAssertFalse(LimitedAccess.isLimited(lock: .unknown, hasCard: true, released: false))
        XCTAssertTrue(PairingFlow.shouldPresent(old: .unknown, new: .needsPairing, suppressed: false))
        XCTAssertNotNil(FirmwareVersionTrust.trusted(cached: FirmwareVersion("1.2.3"), lock: .unknown, pending: nil, serial: "S"))
    }
}

/// Test-side twin of `KeychainCardKeyStore` (which needs the Security framework).
private struct KeyStoreAdapter: CardKeyStore {
    var secrets: SecretStore
    var serial: String
    init(secrets: SecretStore, serial: String) { self.secrets = secrets; self.serial = serial }
    func loadKey() -> [UInt8]? {
        guard let hex = secrets.read(account: LockKeyAccount.account(serial: serial)) else { return nil }
        var out = [UInt8](); var i = hex.startIndex
        while i < hex.endIndex { let j = hex.index(i, offsetBy: 2); out.append(UInt8(hex[i..<j], radix: 16)!); i = j }
        return out
    }
    func saveKey(_ key: [UInt8]) -> Bool {
        return secrets.write(key.map { String(format: "%02x", Int($0)) }.joined(), account: LockKeyAccount.account(serial: serial))
    }
}

final class CardLockTimingTests: XCTestCase {
    private func handshake(_ card: FakeCard, _ store: CardKeyStore) -> ConnectHandshake {
        var u = unlocker(card, store)
        u.pollInterval = 0
        return ConnectHandshake(
            unlock: { try await u.unlock(pairing: false) },
            bind: { try await card.exchange([0x0B, 0x01], reply: 0x0B, timeout: 1) != nil },
            setClock: { _ = try await card.exchange([0xE5, 0, 0, 0, 0], reply: 0xE5, timeout: 1) },
            readInfo: {
                guard let p = try await card.exchange([0x24], reply: 0x24, timeout: 3) else { return nil }
                return CardProtocol.parseDeviceInfo(p)
            })
    }

    // MARK: timings measured on hardware

    func testProvisionedLockedDeviceAfterTheRebootUsesTheStoredKeyBeforePairing() async throws {
        // a3 05 03: locked but provisioned, the RAM key survived the OTA reboot.
        let card = FakeCard()
        let key = (0..<32).map { UInt8($0 + 9) }
        card.ramKey = key
        card.locked = true
        let result = try await handshake(card, MemoryKeyStore(key)).run()
        guard case .ready = result else { return XCTFail("\(result)") }
        XCTAssertEqual(card.sent.map { $0[0] }.prefix(4), [0xA3, 0xE1, 0xA6, 0xA7], "A6/A7 with the stored key, no pairing")
        XCTAssertFalse(card.sent.contains { $0[0] == 0xA5 })
        let a3 = try await card.exchange([0xA3], reply: 0xA3, timeout: 1)
        XCTAssertEqual(CardLockDiagnostics.parse(a3 ?? [])?.provisioned, true, "the fake A3 reports bit 1 for a card that holds a key")
        // [A7,00] (key refused, or unprovisioned): only now the pairing sheet
        let other = FakeCard()
        other.ramKey = (0..<32).map { UInt8($0 + 50) }
        let refused = try await handshake(other, MemoryKeyStore(key)).run()
        guard case .locked(.needsPairing) = refused else { return XCTFail("\(refused)") }
    }

    func testReconnectWindowsAndPollingKeepTheMeasuredCeiling() {
        XCTAssertEqual(FirmwareApplyPolicy.window, 90)
        XCTAssertGreaterThanOrEqual(FirmwareApplyPolicy.reconnectWindow, 90)
        XCTAssertLessThanOrEqual(FirmwareApplyPolicy.reconnectPause, 2_000_000_000, "polls at least every 2 s from the start")
    }
}

/// A3 answers only on the Nth try (a slow first reply right after connect or an OTA reboot).
fileprivate final class SlowA3: CardLockTransport {
    let inner: FakeCard
    var a3Calls = 0
    var timeouts: [Double] = []
    let answerOn: Int
    init(_ inner: FakeCard, answerOn: Int) { self.inner = inner; self.answerOn = answerOn }
    func exchange(_ frame: [UInt8], reply: UInt8, timeout: Double) async throws -> [UInt8]? {
        if frame[0] == 0xA3 {
            a3Calls += 1
            timeouts.append(timeout)
            if a3Calls < answerOn { return nil }
        }
        return try await inner.exchange(frame, reply: reply, timeout: timeout)
    }
}


// MARK: - lost replies (firmware s9c+ sends each reply once and drops it when its buffer pool is empty)

/// Wraps the fake card and drops chosen replies after the card has acted on the request (the device did it, the
/// notification was lost).
fileprivate final class LossyCard: CardLockTransport {
    let inner: FakeCard
    /// opcode -> how many of its replies are lost, in order of arrival
    var drops: [UInt8: Int] = [:]
    var attempts: [UInt8: Int] = [:]
    init(_ inner: FakeCard) { self.inner = inner }
    func exchange(_ frame: [UInt8], reply: UInt8, timeout: Double) async throws -> [UInt8]? {
        let r = try await inner.exchange(frame, reply: reply, timeout: timeout)
        attempts[frame[0], default: 0] += 1
        if let n = drops[frame[0]], n > 0 {
            drops[frame[0]] = n - 1
            return nil
        }
        return r
    }
}

final class LostReplyTests: XCTestCase {
    private let key = (0..<32).map { UInt8($0 + 1) }

    private func lossyUnlocker(_ lossy: LossyCard, key: [UInt8]?, knowledge: LockKnowledge = .lockCapable) -> CardUnlocker {
        let store = MemoryKeyStore()
        if let key = key { store.key = key }
        var u = CardUnlocker(transport: lossy, store: store)
        u.pollInterval = 0
        u.sleep = { _ in }
        u.knowledge = knowledge
        return u
    }

    func testALostA3ReplyIsAskedAgainNotTreatedAsStockOrLocked() async throws {
        let card = FakeCard(); card.locked = false
        let lossy = LossyCard(card)
        lossy.drops[0xA3] = 2
        var learned: [LockKnowledge] = []
        var u = lossyUnlocker(lossy, key: nil)
        u.onKnowledge = { learned.append($0) }
        let r = try await u.unlock()
        XCTAssertEqual(r, .unlocked(.notLocked))
        XCTAssertEqual(lossy.attempts[0xA3], 3, "two lost replies, the third one arrives")
        XCTAssertEqual(learned, [.lockCapable], "never classified as stock")
    }

    func testAllA3RepliesLostOnALockCapableDeviceIsNoResponse() async throws {
        let card = FakeCard()
        let lossy = LossyCard(card)
        lossy.drops[0xA3] = 99
        let r = try await lossyUnlocker(lossy, key: key).unlock()
        XCTAssertEqual(r, .noResponse, "a link problem: not 'locked', not 'pairing needed'")
    }

    func testLostA7ReplyRestartsAtA6WithANewNonceAndNeverResendsTheSameA7() async throws {
        let card = FakeCard()
        card.ramKey = key
        let lossy = LossyCard(card)
        lossy.drops[0xA7] = 1
        let r = try await lossyUnlocker(lossy, key: key).unlock()
        XCTAssertEqual(r, .unlocked(.authenticated))
        let ops = card.sent.map { $0[0] }.filter { [0xA6, 0xA7].contains($0) }
        XCTAssertEqual(ops, [0xA6, 0xA7, 0xA6, 0xA7], "the second A7 follows a new A6")
        let a7s = card.sent.filter { $0[0] == 0xA7 }
        XCTAssertNotEqual(a7s[0], a7s[1], "a different nonce gives a different MAC: the same A7 is never sent twice")
    }

    func testA7LostEveryTimeIsNoResponseNotPairing() async throws {
        let card = FakeCard(); card.ramKey = key
        let lossy = LossyCard(card)
        lossy.drops[0xA7] = 99
        let r = try await lossyUnlocker(lossy, key: key).unlock()
        XCTAssertEqual(r, .noResponse)
        XCTAssertEqual(lossy.attempts[0xA7], 3, "bounded")
    }

    func testLostA6ReplyIsAskedAgainWithoutBurningAnA7() async throws {
        let card = FakeCard(); card.ramKey = key
        let lossy = LossyCard(card)
        lossy.drops[0xA6] = 1
        let r = try await lossyUnlocker(lossy, key: key).unlock()
        XCTAssertEqual(r, .unlocked(.authenticated))
        XCTAssertEqual(card.sent.filter { $0[0] == 0xA7 }.count, 1)
    }

    func testRefusedA7AfterAResentA6IsRetriedBeforeSendingTheUserToPairing() async throws {
        let card = FakeCard(); card.ramKey = key
        let lossy = LossyCard(card)
        lossy.drops[0xA6] = 1     // the first A6 reply is lost, so the device holds a nonce the app never saw
        // the device is rejecting because the card's nonce is not the one the MAC was made from
        let r = try await lossyUnlocker(lossy, key: key).unlock()
        XCTAssertEqual(r, .unlocked(.authenticated), "the resent A6 returns the current nonce, so the first A7 passes")
        // and a genuinely wrong key still ends in pairing after a clean round
        let wrong = FakeCard(); wrong.ramKey = (0..<32).map { UInt8($0 + 9) }
        let r2 = try await lossyUnlocker(LossyCard(wrong), key: key).unlock()
        XCTAssertEqual(r2, .needsPairing)
    }

    func testLostProvisionReplyIsCheckedWithA3NotReportedAsRejected() async throws {
        let card = FakeCard(); card.windowOpen = true
        let lossy = LossyCard(card)
        lossy.drops[0xA5] = 1
        var u = lossyUnlocker(lossy, key: nil)
        u.makeKey = { (0..<32).map { UInt8($0 + 3) } }
        let r = try await u.unlock(pairing: true)
        XCTAssertEqual(r, .unlocked(.paired), "the device took the key: A3 shows it unlocked")
    }

    func testReplyRetryHelpersAreBounded() async throws {
        XCTAssertEqual(ReplyRetry.slices(total: 10).count, ReplyRetry.attempts)
        XCTAssertEqual(ReplyRetry.slices(total: 10).reduce(0, +), 10, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(ReplyRetry.slices(total: 1).min()!, 1.2, "never a uselessly short slice")
        var calls = 0
        let got = try await ReplyRetry.firstReply(waits: [1, 1, 1]) { _ in calls += 1; return calls == 2 ? [9] : nil }
        XCTAssertEqual(got.reply, [9])
        XCTAssertTrue(got.retried)
        XCTAssertEqual(calls, 2)
        calls = 0
        let none = try await ReplyRetry.firstReply(waits: [1, 1, 1]) { _ in calls += 1; return nil }
        XCTAssertNil(none.reply)
        XCTAssertEqual(calls, 3)
    }
}

final class StuckUnlockTests: XCTestCase {
    /// A3 answers, E1 and 24 do not.
    private final class StuckCard: CardLockTransport {
        var sent: [UInt8] = []
        var locked: Bool
        init(locked: Bool) { self.locked = locked }
        func exchange(_ frame: [UInt8], reply: UInt8, timeout: Double) async throws -> [UInt8]? {
            sent.append(frame[0])
            return frame[0] == 0xA3 ? [2, locked ? 1 : 0] + [UInt8](repeating: 0, count: 17) : nil
        }
    }

    func testA3AnsweredButE1And24SilentIsUnresponsiveNotNoResponse() async throws {
        let card = StuckCard(locked: false)
        var u = CardUnlocker(transport: card, store: MemoryKeyStore())
        u.knowledge = .lockCapable
        u.pollInterval = 0; u.sleep = { _ in }
        let r = try await u.unlock()
        XCTAssertEqual(r, .unresponsive)
        XCTAssertTrue(card.sent.contains(0x24), "24 is tried before the card is called stuck")
        XCTAssertFalse(card.sent.contains(0xAF), "never a restart on its own")
    }

    func testALockedCardNeedsNoStatusReadToBeStuck() async throws {
        let card = StuckCard(locked: true)
        var u = CardUnlocker(transport: card, store: MemoryKeyStore())
        u.knowledge = .lockCapable
        u.pollInterval = 0; u.sleep = { _ in }
        let r = try await u.unlock()
        XCTAssertEqual(r, .unresponsive)
        XCTAssertFalse(card.sent.contains(0x24), "a locked card drops 24 anyway")
    }

    func testSilenceFromEverythingIsStillNoResponse() async throws {
        let card = FakeCard(); card.noA3 = true
        var u = CardUnlocker(transport: card, store: MemoryKeyStore())
        u.knowledge = .lockCapable
        u.pollInterval = 0; u.sleep = { _ in }
        let r = try await u.unlock()
        XCTAssertEqual(r, .noResponse, "A3 silent: a link problem, not a stuck card")
    }
}
