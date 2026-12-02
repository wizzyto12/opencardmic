import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

// MARK: - Card access lock
//
// IMPORTANT (read this before touching the lock code): the card keeps the pairing key in RAM only.
// After ANY power loss or restart it boots LOCKED with no key. That is expected behaviour, not an error.
// The app keeps the same 32-byte key in the Keychain and silently re-provisions it (0xA5) the next time it
// connects, so the user never sees anything. A "Device locked - tap to pair" state appears only when the
// app has no key at all (first use), never because the card restarted.
//
// While locked the card answers only: E1 (battery), A1/A3 (diagnostics), A4/A5/A6/A7 (lock, pair, auth) and
// F6/E6 (update control). Everything else is SILENTLY DROPPED: the BLE write succeeds and no notification
// comes back, so a normal read just times out. This is why the unlock step runs before bind/RTC/24 and
// before every sync path.
//
// The key is a secret: it is never logged, never shown, and written only to the Keychain.

/// What is wrong with the lock, for the UI. `unlocked` is also used when the card has no lock firmware.
enum CardLockStatus: Equatable {
    case unlocked
    /// No key stored (first use): the user has to tap "Pair this device".
    case needsPairing
    /// A key is stored but the card refused it and also refused to take it again.
    case provisionFailed

    static let lockedTitle = "Device locked - tap to pair"
    static let lockedMessage = "This device is locked and this phone has no key for it yet. Tap Pair this device to give it one."
    static let provisionFailedMessage = "The device is locked and didn't accept the saved key. Tap Pair this device to set the key again."
    static let ramNote = "The key lives in the device's RAM, so after any power loss or restart the device is locked again. The app then re-provisions it silently from the Keychain. That is expected, not an error."
}

/// Thrown by the connection sequence when the card could not be unlocked. Distinct from a timeout.
struct CardLockFailure: Error, LocalizedError, Equatable {
    let status: CardLockStatus
    var errorDescription: String? {
        switch status {
        case .provisionFailed: return CardLockStatus.provisionFailedMessage
        default: return CardLockStatus.lockedTitle
        }
    }
}

/// A3 diagnostics: exactly 20 bytes, [A3, ver, flags, blocked_run, allowed u32, would_block u32, total u32, dropped u32].
/// flags: bit0 = locked, bit1 = provisioned.
/// The u32 fields are little-endian, like the A6 nonce (verified on hardware: allowed=2 and would_block=2 at boot,
/// dropped incrementing while locked).
struct CardLockDiagnostics: Equatable {
    let version: Int
    let locked: Bool
    let provisioned: Bool
    let blockedRun: Int
    let allowed: UInt32
    let wouldBlock: UInt32
    let total: UInt32
    let dropped: UInt32

    /// `payload` is the notification without the opcode byte (19 bytes).
    static func parse(_ payload: [UInt8]) -> CardLockDiagnostics? {
        guard payload.count == 19 else { return nil }
        func u32(_ at: Int) -> UInt32 { CardLock.decodeLE32(Array(payload[at..<(at + 4)]))! }
        return CardLockDiagnostics(version: Int(payload[0]),
                                   locked: payload[1] & 0x01 != 0,
                                   provisioned: payload[1] & 0x02 != 0,
                                   blockedRun: Int(payload[2]),
                                   allowed: u32(3),
                                   wouldBlock: u32(7),
                                   total: u32(11),
                                   dropped: u32(15))
    }
}

enum CardLock {
    static let opDiagnostics: UInt8 = 0xA3
    static let opProvision: UInt8 = 0xA5
    static let opChallenge: UInt8 = 0xA6
    static let opAuth: UInt8 = 0xA7
    static let keyLength = 32
    static let macLength = 32

    static func encodeProvision(key: [UInt8]) -> [UInt8] { [opProvision] + key }
    static func encodeChallenge() -> [UInt8] { [opChallenge] }
    static func encodeAuth(mac: [UInt8]) -> [UInt8] { [opAuth] + mac }
    static func encodeDiagnostics() -> [UInt8] { [opDiagnostics] }

    /// The nonce is signed as 4 bytes, little-endian (the same bytes the card sent in A6).
    static func encodeLE32(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
    }

    static func decodeLE32(_ b: [UInt8]) -> UInt32? {
        guard b.count == 4 else { return nil }
        return UInt32(b[0]) | (UInt32(b[1]) << 8) | (UInt32(b[2]) << 16) | (UInt32(b[3]) << 24)
    }

    /// Payload of an A6 reply (opcode removed): exactly the 4 nonce bytes.
    static func parseNonce(_ payload: [UInt8]) -> [UInt8]? {
        payload.count == 4 ? payload : nil
    }

    /// HMAC-SHA256(key, message). CryptoKit on Apple platforms; the Foundation-only SHA-256 elsewhere (Linux tests).
    static func hmacSHA256(key: [UInt8], message: [UInt8]) -> [UInt8] {
        #if canImport(CryptoKit)
        return Array(HMAC<SHA256>.authenticationCode(for: Data(message), using: SymmetricKey(data: Data(key))))
        #else
        return portableHMACSHA256(key: key, message: message)
        #endif
    }

    /// RFC 2104 on top of SHA256Hasher. Always compiled so tests can check it against CryptoKit-independent vectors.
    static func portableHMACSHA256(key: [UInt8], message: [UInt8]) -> [UInt8] {
        func sha(_ d: [UInt8]) -> [UInt8] {
            var h = SHA256Hasher()
            h.update(Data(d))
            return h.finalize()
        }
        var k = key
        if k.count > 64 { k = sha(k) }
        k += [UInt8](repeating: 0, count: 64 - k.count)
        let inner = sha(k.map { $0 ^ 0x36 } + message)
        return sha(k.map { $0 ^ 0x5c } + inner)
    }

    static func authMAC(key: [UInt8], nonce: [UInt8]) -> [UInt8] {
        hmacSHA256(key: key, message: nonce)
    }

    static func generateKey() -> [UInt8] {
        var rng = SystemRandomNumberGenerator()
        return (0..<keyLength).map { _ in UInt8.random(in: 0...255, using: &rng) }
    }
}

// MARK: - connection sequence (pure, testable)

/// One request/response exchange with the card.
protocol CardLockTransport {
    /// Writes `frame` and waits up to `timeout` seconds for a notification whose opcode is `reply`.
    /// Returns its payload (opcode removed), or nil when nothing arrived (the card dropped the command, or timed out).
    func exchange(_ frame: [UInt8], reply: UInt8, timeout: Double) async throws -> [UInt8]?
}

/// Where the 32-byte key lives (the Keychain in the app).
protocol CardKeyStore {
    func loadKey() -> [UInt8]?
    /// False when the key could not be stored.
    func saveKey(_ key: [UInt8]) -> Bool
}

enum UnlockPath: Equatable {
    /// A3 said locked=0, or A3 got no reply (older firmware without the lock): a plain card.
    case notLocked
    /// A6 + A7 accepted.
    case authenticated
    /// A7 was rejected (the card restarted and lost its RAM key); the same stored key was sent again with A5.
    case reprovisioned
    /// First use: a new key was generated, stored and provisioned.
    case paired
}

enum UnlockOutcome: Equatable {
    case unlocked(UnlockPath)
    /// No key stored and the user has not asked to pair.
    case needsPairing
    /// The card refused the key and the re-provisioning (or the first provisioning) got no [A5, 01].
    case provisionFailed
    /// Not even the battery query was answered: a link problem, not a lock problem.
    case noResponse
}

struct CardUnlocker {
    let transport: CardLockTransport
    let store: CardKeyStore
    var replyTimeout: Double = 2
    var makeKey: () -> [UInt8] = CardLock.generateKey
    var log: (String) -> Void = { _ in }

    /// subscribe -> A3 (allowed while locked, always exactly 20 bytes, so no timeout guessing) -> battery.
    /// A3 silent: older firmware without the lock, a plain card; carry on exactly as before.
    /// A3 locked=0: nothing to do. A3 locked=1: with a stored key A6/A7 (A5 + same key on [A7, 00]); with no key
    /// "needs pairing", and only when `allowPairing` is set a new key is generated, stored and provisioned.
    /// Never loops: every branch ends after at most one provisioning attempt.
    func unlock(allowPairing: Bool) async throws -> UnlockOutcome {
        var lockedFlag = false
        if let a3 = try await transport.exchange(CardLock.encodeDiagnostics(), reply: CardLock.opDiagnostics, timeout: replyTimeout),
           let d = CardLockDiagnostics.parse(a3) {
            lockedFlag = d.locked
        } else {
            // Stock firmware ignores 0xA3. Hand the card straight back to the old handshake (bind, clock, 0x24)
            // without sending anything else: a stock card with an unset clock answers nothing until it gets E5.
            log("A3 got no usable reply: treating the card as a plain card without a lock")
            return .unlocked(.notLocked)
        }
        guard try await transport.exchange([CardProtocol.opBattery], reply: CardProtocol.opBattery, timeout: replyTimeout) != nil else {
            return .noResponse
        }
        guard lockedFlag else { return .unlocked(.notLocked) }
        if let key = store.loadKey(), key.count == CardLock.keyLength {
            guard let nonceReply = try await transport.exchange(CardLock.encodeChallenge(), reply: CardLock.opChallenge, timeout: replyTimeout),
                  let nonce = CardLock.parseNonce(nonceReply) else {
                return .noResponse
            }
            let mac = CardLock.authMAC(key: key, nonce: nonce)
            guard let auth = try await transport.exchange(CardLock.encodeAuth(mac: mac), reply: CardLock.opAuth, timeout: replyTimeout),
                  auth.count == 1 else {
                return .noResponse
            }
            if auth[0] == 0x01 { return .unlocked(.authenticated) }
            log("Card rejected the stored key (it restarted and lost its RAM key); re-provisioning silently")
            return try await provision(key) ? .unlocked(.reprovisioned) : .provisionFailed
        }
        guard allowPairing else { return .needsPairing }
        let key = makeKey()
        guard store.saveKey(key) else {
            log("Couldn't save the new key to the Keychain; not provisioning the card")
            return .provisionFailed
        }
        // The key is stored first on purpose: if the card applies A5 but the reply is lost, the next connect
        // still has the key and re-provisions it silently.
        return try await provision(key) ? .unlocked(.paired) : .provisionFailed
    }

    private func provision(_ key: [UInt8]) async throws -> Bool {
        guard let r = try await transport.exchange(CardLock.encodeProvision(key: key), reply: CardLock.opProvision, timeout: replyTimeout) else {
            return false
        }
        return r == [0x01]
    }
}
