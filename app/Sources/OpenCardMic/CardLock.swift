import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

// MARK: - Card access lock
//
// IMPORTANT (read this before touching the lock code), firmware s6a and later:
// - While locked the card answers only A3, A5-A8, E1 (battery) and F3/E4 (switch-off, query). Everything else is dropped.
// - Every Bluetooth connection starts LOCKED. Each connect unlocks with A3 -> A6 -> nonce -> A7 <HMAC>. The card
//   consumes every nonce, so there is exactly one A7 try per A6.
// - The key lives in the card's RAM only. After a restart (empty battery, long press) A7 returns [A7, 00]. The
//   app can NOT re-provision silently: A5 <key> is accepted only while a 60-second pairing window is open, which
//   the user opens by pressing the device button 5 times quickly. Outside the window the card answers [A5, 00].
// - A8 -> [A8, presses, window_open] reports the progress of the 5 presses; it is allowed while locked.
// - While locked the card silently drops everything else (the write succeeds, no reply), including 0B, E5, 24 and the
//   firmware-update commands F6/E6. So nothing but A3/A5/A6/A7/A8 may run before the unlock succeeded.
// - A card that never answers A3 is a stock card without the lock: the legacy path, nothing extra is sent.
//
// A new random key is generated for every pairing. The key is a secret: never logged, never shown, only stored
// in the Keychain.

/// What is wrong with the lock, for the UI. `unlocked` is also used when the card has no lock firmware.
enum CardLockStatus: Equatable {
    /// Not probed yet (launch, foreground, a newly selected device). Not a lock: nothing is hidden for it.
    case unknown
    case unlocked
    /// The device is locked and this phone has no working key: the user has to pair.
    case needsPairing
    /// The device took no key (A5 refused).
    case pairRejected
    /// The pairing window never opened.
    case pairTimedOut

    /// The device needs the five-press pairing: needs-pairing, refused or timed out.
    var isLocked: Bool {
        switch self {
        case .needsPairing, .pairRejected, .pairTimedOut: return true
        case .unknown, .unlocked: return false
        }
    }

    static let lockedTitle = "Device locked"
    static let pairRejectedMessage = "The device didn't accept the pairing. Try again."
    static let pairTimedOutMessage = "Pairing timed out. Try again."
}

/// Thrown by the connection sequence when the card could not be unlocked. Distinct from a timeout.
struct CardLockFailure: Error, LocalizedError, Equatable {
    let status: CardLockStatus
    var errorDescription: String? {
        switch status {
        case .pairRejected: return CardLockStatus.pairRejectedMessage
        case .pairTimedOut: return CardLockStatus.pairTimedOutMessage
        default: return CardLockStatus.lockedTitle
        }
    }
}

/// A8 reply: [A8, presses, window_open].
struct CardPairingState: Equatable {
    let presses: Int
    let windowOpen: Bool
    /// `payload` is the notification without the opcode byte (2 bytes).
    static func parse(_ payload: [UInt8]) -> CardPairingState? {
        guard payload.count == 2 else { return nil }
        return CardPairingState(presses: Int(payload[0]), windowOpen: payload[1] != 0)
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
    static let opPairStatus: UInt8 = 0xA8
    static let keyLength = 32
    static let macLength = 32

    static func encodeProvision(key: [UInt8]) -> [UInt8] { [opProvision] + key }
    static func encodeChallenge() -> [UInt8] { [opChallenge] }
    static func encodeAuth(mac: [UInt8]) -> [UInt8] { [opAuth] + mac }
    static func encodeDiagnostics() -> [UInt8] { [opDiagnostics] }
    static func encodePairStatus() -> [UInt8] { [opPairStatus] }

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
    /// The user pressed the button 5 times; a new key was generated, stored and accepted with A5.
    case paired
}

enum UnlockOutcome: Equatable {
    case unlocked(UnlockPath)
    /// Locked, and there is no key or the card rejected it ([A7, 00]).
    case needsPairing
    /// A5 got [A5, 00] (or no reply).
    case pairRejected
    /// The pairing window did not open in time.
    case pairTimedOut
    /// The card stopped answering: a link problem, not a lock problem.
    case noResponse
}

struct CardUnlocker {
    let transport: CardLockTransport
    let store: CardKeyStore
    var replyTimeout: Double = 2
    /// A3 after a connect or an OTA reboot took 0.4 to 1.1 s on hardware; allow well beyond that, and ask twice before
    /// a device is called a stock card (or a lock-capable one is called silent).
    var a3Timeout: Double = 3
    var a3Attempts = 2
    var makeKey: () -> [UInt8] = CardLock.generateKey
    var log: (String) -> Void = { _ in }
    /// This device has answered A3 before. For it a silent A3 is a link problem (retry), never "a stock card".
    var lockCapable = false
    /// Called the first time (and every time) A3 gets a usable reply.
    var onLockCapable: () -> Void = {}
    var pollInterval: Double = 0.5
    var pairWindow: Double = 60
    var sleep: (Double) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    var now: () -> Date = Date.init

    /// Connect opener. A3 first (allowed while locked, always 20 bytes): silent means a stock card, legacy path.
    /// Locked with a stored key: one A6, one A7. [A7, 01] unlocks; [A7, 00] means the card lost its RAM key and
    /// the user has to pair again. With `pairing` set (the user tapped "Pair this device") the auth round is
    /// skipped and the pairing procedure runs. Nothing is retried and no key is ever sent outside a pairing.
    func unlock(pairing: Bool = false, progress: ((Int) -> Void)? = nil) async throws -> UnlockOutcome {
        var a3Reply: [UInt8]?
        for attempt in 1...max(1, a3Attempts) {
            a3Reply = try await transport.exchange(CardLock.encodeDiagnostics(), reply: CardLock.opDiagnostics, timeout: a3Timeout)
            if a3Reply.flatMap({ CardLockDiagnostics.parse($0) }) != nil { break }
            if attempt < a3Attempts { log("A3 got no reply (attempt \(attempt)), asking again") }
        }
        guard let a3 = a3Reply, let d = CardLockDiagnostics.parse(a3) else {
            if lockCapable {
                log("A3 got no reply from a device that has answered it before: a slow link, not a stock card")
                return .noResponse
            }
            // Stock firmware ignores 0xA3. Hand the card straight back to the old handshake (bind, clock, 0x24)
            // without sending anything else: a stock card with an unset clock answers nothing until it gets E5.
            log("A3 got no usable reply: treating the card as a plain card without a lock")
            return .unlocked(.notLocked)
        }
        onLockCapable()
        // E1 is on the allowed list while locked (s6a), so it works as the liveness check either way.
        guard try await transport.exchange([CardProtocol.opBattery], reply: CardProtocol.opBattery, timeout: replyTimeout) != nil else {
            return .noResponse
        }
        if !d.locked { return .unlocked(.notLocked) }
        if !pairing {
            guard let key = store.loadKey(), key.count == CardLock.keyLength else { return .needsPairing }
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
            log("Device rejected the stored key (it restarted); pairing is needed")
            return .needsPairing
        }
        return try await pair(progress: progress)
    }

    /// Polls A8 until the pairing window is open, then sends A5 with a NEW random key (stored first, so a lost
    /// reply does not lose the key). Gives up after `pairWindow` seconds.
    private func pair(progress: ((Int) -> Void)?) async throws -> UnlockOutcome {
        let deadline = now().addingTimeInterval(pairWindow)
        while true {
            guard let reply = try await transport.exchange(CardLock.encodePairStatus(), reply: CardLock.opPairStatus, timeout: replyTimeout),
                  let st = CardPairingState.parse(reply) else {
                return .noResponse
            }
            progress?(st.presses)
            if st.windowOpen { break }
            if now() >= deadline { return .pairTimedOut }
            try await sleep(pollInterval)
        }
        let key = makeKey()
        guard store.saveKey(key) else {
            log("Couldn't save the new key to the Keychain; not sending it to the device")
            return .pairRejected
        }
        guard let r = try await transport.exchange(CardLock.encodeProvision(key: key), reply: CardLock.opProvision, timeout: replyTimeout),
              r == [0x01] else {
            return .pairRejected
        }
        return .unlocked(.paired)
    }
}

// MARK: - connect order (pure, testable)

/// The order of a connection after the subscriptions: A3 + unlock first, only then 0B, E5 and 24. A locked card
/// silently drops all three, so running them first would fail the connection with a handshake timeout before the
/// lock was ever looked at. A silent A3 (stock firmware) unlocks as the legacy path, so the old handshake follows.
struct ConnectHandshake {
    var unlock: () async throws -> UnlockOutcome
    /// True when the card acknowledged 0B. Not required.
    var bind: () async throws -> Bool
    var setClock: () async throws -> Void
    /// nil when 24 got no reply.
    var readInfo: () async throws -> DeviceInfo?

    enum Result {
        case ready(DeviceInfo)
        /// Still locked (needs pairing, pairing failed) or the link died: the handshake was not attempted.
        case locked(UnlockOutcome)
        case noStatusReply
    }

    func run() async throws -> Result {
        let outcome = try await unlock()
        guard case .unlocked = outcome else { return .locked(outcome) }
        _ = try await bind()
        try await setClock()
        guard let info = try await readInfo() else { return .noStatusReply }
        return .ready(info)
    }
}

// MARK: - per-device keys

/// Minimal secret storage (the Keychain in the app) so key handling can be tested without it.
protocol SecretStore {
    func read(account: String) -> String?
    func write(_ value: String, account: String) -> Bool
    func delete(account: String)
}

enum LockKeyAccount {
    /// The single key every device shared before keys became per device.
    static let legacy = "card-lock-key"
    static func account(serial: String) -> String { return "\(legacy).\(serial)" }
}

enum LockKeyMigration {
    /// Moves the old single key to the currently selected device, once, and removes the old item. With no selected
    /// device the old key stays where it is. A device that already has its own key keeps it.
    @discardableResult
    static func migrate(store: SecretStore, selectedSerial: String?) -> Bool {
        guard let legacy = store.read(account: LockKeyAccount.legacy) else { return false }
        guard let serial = selectedSerial else { return false }
        let target = LockKeyAccount.account(serial: serial)
        if store.read(account: target) == nil {
            guard store.write(legacy, account: target) else { return false }
        }
        store.delete(account: LockKeyAccount.legacy)
        return true
    }
}
