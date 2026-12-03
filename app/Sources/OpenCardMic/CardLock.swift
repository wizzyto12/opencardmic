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
    /// A3 answers but E1 (and, when unlocked, 24) do not: the card's firmware is stuck.
    case unresponsive
}

/// Newer firmware sends each reply as one notification and drops it when its buffer pool is momentarily empty (no retry
/// on the device). A missing reply is therefore not an answer: an idempotent request is asked again, a bounded number of
/// times, with the wait split over the attempts so the total stays what it was. Never use this for a request that must
/// not be repeated (A7 for the same nonce, E6, start/stop recording, delete).
enum ReplyRetry {
    static let attempts = 3

    /// Equal slices of `total`, at least `minimum` long.
    static func slices(total: Double, attempts: Int = ReplyRetry.attempts, minimum: Double = 1.2) -> [Double] {
        let n = max(1, attempts)
        return Array(repeating: max(minimum, total / Double(n)), count: n)
    }

    /// Calls `exchange(wait)` until a reply arrives; nil only when every attempt stayed silent. `retried` says whether
    /// the reply came after at least one resend.
    static func firstReply(waits: [Double],
                           _ exchange: (Double) async throws -> [UInt8]?) async rethrows -> (reply: [UInt8]?, retried: Bool) {
        for (i, w) in waits.enumerated() {
            if let r = try await exchange(w) { return (r, i > 0) }
        }
        return (nil, waits.count > 1)
    }
}

extension CardLockTransport {
    /// An idempotent request, resent when its reply is lost.
    func exchangeRetrying(_ frame: [UInt8], reply: UInt8, total: Double, attempts: Int = ReplyRetry.attempts) async throws -> (reply: [UInt8]?, retried: Bool) {
        return try await ReplyRetry.firstReply(waits: ReplyRetry.slices(total: total, attempts: attempts)) {
            try await self.exchange(frame, reply: reply, timeout: $0)
        }
    }
}

/// What the app knows about a device's lock firmware, remembered per serial.
enum LockKnowledge: Equatable {
    /// Never answered A3.
    case unknown
    /// Has answered A3: it has the lock firmware, so silence is a slow link.
    case lockCapable
    /// Answered 24 but not A3.
    case stock
}

/// Waits and budgets for the Bluetooth link. Measured on hardware: connect to A3 0.4 to 1.1 s, E1 30 to 90 ms. Radio
/// conditions can slow that down for a while, so everything is generous; only commands that are *expected* to stay
/// silent (stop, bind on old firmware, list/fetch tails) keep short waits.
enum LinkTimeouts {
    static let connect: Double = 15
    static let command: Double = 10
    static let a3LockCapable: Double = 10
    static let a3Unknown: Double = 5
    static let a3Stock: Double = 2
    /// For frames sent only for their effect (bind, clock): the answer, if any, is not needed.
    static let noReplyWait: Double = 0.3
    /// Total time a lock-capable device that stays silent is reconnected and retried before "Can't reach the device".
    static let silentRetryBudget: TimeInterval = 30
}

/// The device answered the link but not its commands, for longer than the retry budget.
struct DeviceUnreachable: Error, LocalizedError {
    static let message = Copy.Link.unreachable
    var errorDescription: String? { return DeviceUnreachable.message }
}

/// The device answers A3 but not its vendor commands: it needs a restart.
struct DeviceStuck: Error, LocalizedError {
    var errorDescription: String? { return Copy.Restart.stuckTitle }
}

enum LinkRetry {
    /// Silence (not a lock, not a refusal) is retried by reconnecting until the budget is used up.
    static func shouldRetry(error: Error, elapsed: TimeInterval, budget: TimeInterval = LinkTimeouts.silentRetryBudget) -> Bool {
        if error is DeviceStuck { return StuckRetry.shouldRetry(elapsed: elapsed) }
        return error is DeviceUnreachable && elapsed < budget
    }
}

struct CardUnlocker {
    let transport: CardLockTransport
    let store: CardKeyStore
    var replyTimeout: Double = LinkTimeouts.command
    var makeKey: () -> [UInt8] = CardLock.generateKey
    var log: (String) -> Void = { _ in }
    /// What is remembered about this device. Decides how long A3 is waited for and what silence means.
    var knowledge: LockKnowledge = .unknown
    /// Called when A3 answers (lock-capable) or when 24 answers while A3 does not (stock).
    var onKnowledge: (LockKnowledge) -> Void = { _ in }
    var pollInterval: Double = 0.5
    var pairWindow: Double = 60
    var sleep: (Double) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    var now: () -> Date = Date.init

    /// Connect opener. A3 first (allowed while locked, always 20 bytes): silent means a stock card, legacy path.
    /// Locked with a stored key: one A6, one A7. [A7, 01] unlocks; [A7, 00] means the card lost its RAM key and
    /// the user has to pair again. With `pairing` set (the user tapped "Pair this device") the auth round is
    /// skipped and the pairing procedure runs. Nothing is retried and no key is ever sent outside a pairing.
    func unlock(pairing: Bool = false, progress: ((CardPairingState) -> Void)? = nil) async throws -> UnlockOutcome {
        let a3Wait: Double
        switch knowledge {
        case .lockCapable: a3Wait = LinkTimeouts.a3LockCapable
        case .unknown: a3Wait = LinkTimeouts.a3Unknown
        case .stock: a3Wait = LinkTimeouts.a3Stock
        }
        let a3Reply = try await transport.exchangeRetrying(CardLock.encodeDiagnostics(), reply: CardLock.opDiagnostics, total: a3Wait).reply
        guard let a3 = a3Reply, let d = CardLockDiagnostics.parse(a3) else {
            switch knowledge {
            case .lockCapable:
                // Never "stock", never an error shown for lost replies: the caller reconnects and retries.
                log("A3 got no reply from a device that has answered it before: a slow link or lost replies")
                return .noResponse
            case .stock:
                log("A3 got no reply from a device known to be plain: legacy handshake")
                return .unlocked(.notLocked)
            case .unknown:
                // Silence alone proves nothing: a stock device answers 24, a locked one drops it.
                log("A3 got no reply: bind + clock, then 24 to tell a plain card from a locked one")
                // A stock card with an unset clock answers nothing until it has the time (what the old handshake does
                // first). A locked device drops both frames without harm. No reply is expected, so no real wait.
                _ = try await transport.exchange(CardProtocol.encodeBind(), reply: CardProtocol.opBind, timeout: LinkTimeouts.noReplyWait)
                _ = try await transport.exchange(CardProtocol.encodeRtc(CardProtocol.deviceRtcEpoch(now: now(), timeZone: .current)),
                                                 reply: CardProtocol.opRtc, timeout: LinkTimeouts.noReplyWait)
                let probe = try await transport.exchangeRetrying(CardProtocol.encodeSimple(CardProtocol.opDeviceInfo),
                                                                 reply: CardProtocol.opDeviceInfo, total: LinkTimeouts.a3Unknown)
                if probe.reply != nil {
                    log("24 answered but A3 did not: a plain card without a lock")
                    onKnowledge(.stock)
                    return .unlocked(.notLocked)
                }
                log("Neither A3 nor 24 answered: no response")
                return .noResponse
            }
        }
        onKnowledge(.lockCapable)
        // E1 is on the allowed list while locked (s6a), so it works as the liveness check either way.
        guard try await transport.exchangeRetrying([CardProtocol.opBattery], reply: CardProtocol.opBattery, total: replyTimeout).reply != nil else {
            // E1 is allowed while locked and A3 just answered: if 24 is silent too (or the card is locked and drops it
            // anyway) the firmware is stuck, not the link.
            var statusAnswered = false
            if !d.locked {
                statusAnswered = try await transport.exchangeRetrying(CardProtocol.encodeSimple(CardProtocol.opDeviceInfo),
                                                                      reply: CardProtocol.opDeviceInfo, total: replyTimeout).reply != nil
            }
            if StuckDetector.isStuck(a3Answered: true, batteryAnswered: false, statusAnswered: statusAnswered, locked: d.locked) {
                log("A3 answers but E1 and 24 do not: the device is stuck")
                return .unresponsive
            }
            return .noResponse
        }
        if !d.locked { return .unlocked(.notLocked) }
        let key = store.loadKey().flatMap { $0.count == CardLock.keyLength ? $0 : nil }
        if !pairing {
            guard let key = key else { return .needsPairing }
            return try await authenticate(key: key)
        }
        // A pairing request is consent to pair, not proof that pairing is needed. A device that reports a key and a phone
        // that holds one authenticate first; the pairing window is entered only when that is refused for certain.
        if d.provisioned, let key = key {
            log("Pairing was requested but the device reports a key and this phone has one: authenticating first")
            let outcome = try await authenticate(key: key)
            if outcome != .needsPairing { return outcome }
            log("The stored key was refused: starting the pairing")
        }
        return try await pair(progress: progress)
    }

    /// A6 then A7 with the stored key. A nonce can be used once: when the A7 reply is lost the round starts again at A6
    /// (a new nonce), A7 is never sent twice for the same nonce. A refused A7 (`A7 00`) means "pair again" only when the
    /// round was clean; after a resent A6 the nonce the MAC was made from may not be the one the device holds, so that
    /// round is repeated instead of sending the user to pairing.
    private func authenticate(key: [UInt8]) async throws -> UnlockOutcome {
        let rounds = 3
        for round in 1...rounds {
            let challenge = try await transport.exchangeRetrying(CardLock.encodeChallenge(), reply: CardLock.opChallenge, total: replyTimeout)
            guard let nonceReply = challenge.reply, let nonce = CardLock.parseNonce(nonceReply) else {
                log("A6 got no reply (round \(round))")
                continue
            }
            let mac = CardLock.authMAC(key: key, nonce: nonce)
            guard let auth = try await transport.exchange(CardLock.encodeAuth(mac: mac), reply: CardLock.opAuth, timeout: replyTimeout),
                  auth.count == 1 else {
                log("A7 got no reply (round \(round)): starting again at A6 with a new nonce")
                continue
            }
            if auth[0] == 0x01 { return .unlocked(.authenticated) }
            if challenge.retried && round < rounds {
                log("A7 refused after a resent A6: the nonce may not match, starting again")
                continue
            }
            log("Device rejected the stored key (it restarted); pairing is needed")
            return .needsPairing
        }
        // Lost replies are a link problem, never "locked" or "pairing needed".
        return .noResponse
    }

    /// Polls A8 until the pairing window is open, then sends A5 with a NEW random key (stored first, so a lost
    /// reply does not lose the key). Gives up after `pairWindow` seconds.
    private func pair(progress: ((CardPairingState) -> Void)?) async throws -> UnlockOutcome {
        let deadline = now().addingTimeInterval(pairWindow)
        while true {
            guard let reply = try await transport.exchangeRetrying(CardLock.encodePairStatus(), reply: CardLock.opPairStatus, total: replyTimeout).reply,
                  let st = CardPairingState.parse(reply) else {
                return .noResponse
            }
            progress?(st)
            if st.windowOpen { break }
            if now() >= deadline { return .pairTimedOut }
            try await sleep(pollInterval)
        }
        let previous = store.loadKey().flatMap { $0.count == CardLock.keyLength ? $0 : nil }
        let key = makeKey()
        guard store.saveKey(key) else {
            log("Couldn't save the new key to the Keychain; not sending it to the device")
            return .pairRejected
        }
        // A definitive refusal means the device did not take the new key: the key it may still hold is the old one.
        func refused() -> UnlockOutcome {
            if let old = previous, store.saveKey(old) { log("A5 was refused: the previous key is kept") }
            return .pairRejected
        }
        let provision = try await transport.exchange(CardLock.encodeProvision(key: key), reply: CardLock.opProvision, timeout: replyTimeout)
        if let r = provision { return r == [0x01] ? .unlocked(.paired) : refused() }
        // The reply was lost. The key may have been stored on the device: ask A3, which reports this connection's state.
        log("A5 got no reply: checking with A3 whether the device took the key")
        let check = try await transport.exchangeRetrying(CardLock.encodeDiagnostics(), reply: CardLock.opDiagnostics, total: replyTimeout).reply
        guard let a3 = check, let d = CardLockDiagnostics.parse(a3) else { return .noResponse }
        if !d.locked { return .unlocked(.paired) }
        // Still locked: the device did not take it. Once more, inside the same window.
        if let r = try await transport.exchange(CardLock.encodeProvision(key: key), reply: CardLock.opProvision, timeout: replyTimeout) {
            return r == [0x01] ? .unlocked(.paired) : refused()
        }
        return .noResponse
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
