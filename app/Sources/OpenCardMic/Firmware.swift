import Foundation

/// "v19.29.26" as reported by opcode 24 / E3, or "19.29.26" as published by the server.
struct FirmwareVersion: Comparable, Hashable, Codable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    init?(_ string: String) {
        var text = Substring(string.trimmingCharacters(in: .whitespacesAndNewlines))
        if text.first == "v" || text.first == "V" { text = text.dropFirst() }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var numbers: [Int] = []
        for p in parts {
            guard !p.isEmpty, p.count <= 3, p.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let n = Int(p) else { return nil }
            numbers.append(n)
        }
        self.init(major: numbers[0], minor: numbers[1], patch: numbers[2])
    }

    init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let v = FirmwareVersion(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad firmware version"))
        }
        self = v
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(description)
    }

    static func < (a: FirmwareVersion, b: FirmwareVersion) -> Bool {
        return (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch)
    }

    var description: String { return "\(major).\(minor).\(patch)" }
}

enum OtaTarget: String, Codable, Equatable {
    case main
    case mcu
    case wifi

    var prepareSelector: UInt8 {
        switch self {
        case .mcu: return 0x00
        case .main: return 0x01
        case .wifi: return 0x04
        }
    }

    var triggerSelector: UInt8 {
        switch self {
        case .mcu: return 0x01
        case .main: return 0x02
        case .wifi: return 0x03
        }
    }
}

struct FirmwarePart: Codable, Equatable {
    let target: OtaTarget
    let size: Int
    let sha256: String
    let md5: String

    var md5Bytes: [UInt8]? {
        let chars = Array(md5.utf8)
        guard chars.count == 32 else { return nil }
        var out: [UInt8] = []
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: return c - 0x30
            case 0x61...0x66: return c - 0x61 + 10
            case 0x41...0x46: return c - 0x41 + 10
            default: return nil
            }
        }
        var i = 0
        while i < 32 {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        return out
    }
}

struct FirmwareRelease: Codable, Equatable {
    let id: String
    let model: String
    let version: FirmwareVersion
    let minSupported: FirmwareVersion
    let parts: [FirmwarePart]

    var totalBytes: Int { return parts.reduce(0) { $0 + $1.size } }
    var largestPartBytes: Int { return parts.map { $0.size }.max() ?? 0 }
}

/// Reply of `GET /v1/phone/firmware/latest`; only the release is used, the status is recomputed by `FirmwarePolicy`.
struct FirmwareLatestResponse: Decodable {
    let release: FirmwareRelease?
}

enum FirmwareStatus: Equatable {
    case unknown
    case upToDate
    case available(FirmwareRelease)
    case required(FirmwareRelease)

    var release: FirmwareRelease? {
        switch self {
        case .available(let r), .required(let r): return r
        case .unknown, .upToDate: return nil
        }
    }

    var isRequired: Bool {
        if case .required = self { return true }
        return false
    }
}

enum FirmwareBlocker: Equatable {
    case lowBattery
    case recording
    case onCall
    case phoneBattery
    case noSpace

    var text: String {
        switch self {
        case .lowBattery: return "Charge the device to \(FirmwarePolicy.minDeviceBattery)%."
        case .recording: return "Stop recording to install."
        case .onCall: return "Finish your call to install."
        case .phoneBattery: return "Plug in your iPhone to install."
        case .noSpace: return "Free up space on the device."
        }
    }
}

/// What the preflight needs; `nil` means unknown and never blocks. Only what could be lost (a recording, a call) or
/// leave the device or phone without power blocks; Wi-Fi and USB-disk mode are switched off by `FirmwarePrepare`.
struct FirmwarePreflightInput: Equatable {
    var deviceBattery: Int?
    var deviceRecording: Bool
    var deviceFreeKB: Int?
    var phoneCallActive: Bool
    var phoneBattery: Int?
    var phoneCharging: Bool
}

struct FirmwareNotice: Equatable {
    let text: String
    let required: Bool
}

enum FirmwarePolicy {
    static let minDeviceBattery = 30
    static let minPhoneBattery = 20
    /// Only duplicate calls are suppressed: the server is asked again every time Home appears, the app returns to the
    /// foreground or Device Info opens, unless it was asked less than this long ago. There is no long-lived result.
    static let checkDebounce: TimeInterval = 60

    /// A release only counts for the server that offered it. A required update pauses sync only when that server
    /// is the configured one and the last check against it succeeded; otherwise it degrades to a non-blocking
    /// "available". A release stored without a server key (older versions) is never authoritative.
    static func status(device: FirmwareVersion?,
                       release: FirmwareRelease?,
                       releaseServer: String?,
                       currentServer: String?,
                       lastCheckOK: Bool) -> FirmwareStatus {
        guard let device = device else { return .unknown }
        guard let release = release, let current = currentServer else { return .upToDate }
        if let owner = releaseServer, owner != current { return .upToDate }
        let authoritative = lastCheckOK && releaseServer == current
        if device < release.minSupported { return authoritative ? .required(release) : .available(release) }
        if device < release.version { return .available(release) }
        return .upToDate
    }

    /// Only the unmet requirements, in a fixed order.
    static func preflight(_ i: FirmwarePreflightInput, release: FirmwareRelease) -> [FirmwareBlocker] {
        var out: [FirmwareBlocker] = []
        if let b = i.deviceBattery, b < minDeviceBattery { out.append(.lowBattery) }
        if i.deviceRecording { out.append(.recording) }
        if i.phoneCallActive { out.append(.onCall) }
        if let b = i.phoneBattery, b < minPhoneBattery, !i.phoneCharging { out.append(.phoneBattery) }
        if let free = i.deviceFreeKB, free < requiredFreeKB(release) { out.append(.noSpace) }
        return out
    }

    static func requiredFreeKB(_ release: FirmwareRelease) -> Int {
        return (release.largestPartBytes + 1023) / 1024
    }

    static func notice(_ status: FirmwareStatus) -> FirmwareNotice? {
        switch status {
        case .required: return FirmwareNotice(text: "Update required", required: true)
        case .available: return FirmwareNotice(text: "Update available", required: false)
        case .unknown, .upToDate: return nil
        }
    }

    static func syncPaused(_ status: FirmwareStatus) -> Bool {
        return status.isRequired
    }

    /// Why a server check is being considered.
    enum CheckTrigger: Equatable {
        /// Home appeared, the app came to the foreground, Device Info opened, or a device read finished.
        case appeared
        /// Pull to refresh, "Check for Updates", opening the update sheet, a changed server.
        case explicit
        /// The once-a-day check while the app runs in the background.
        case daily
    }

    static func shouldCheck(lastAttempt: Date?, now: Date, trigger: CheckTrigger) -> Bool {
        switch trigger {
        case .explicit:
            return true
        case .appeared:
            guard let last = lastAttempt else { return true }
            return now.timeIntervalSince(last) >= checkDebounce || now < last
        case .daily:
            guard let last = lastAttempt else { return true }
            return now.timeIntervalSince(last) >= dailyInterval || now < last
        }
    }
}

/// The device version that may be used for status and display. After a restart the device boots locked and drops the
/// version read, so the version cached before the update is stale: unknown while the lock says locked, and unknown from the
/// apply trigger until a fresh read has resolved the pending install.
enum FirmwareVersionTrust {
    static func trusted(cached: FirmwareVersion?, lock: CardLockStatus, pending: PendingInstall?, serial: String) -> FirmwareVersion? {
        if lock.isLocked { return nil }
        if let p = pending, p.serial == serial, p.phase == .restarting, !p.reported { return nil }
        return cached
    }
}

enum FirmwarePhase: String, Codable, Equatable {
    case downloading
    case installing
    case restarting

    var label: String {
        switch self {
        case .downloading: return "Downloading"
        case .installing: return "Installing"
        case .restarting: return "Restarting"
        }
    }
}

struct FirmwareProgress: Equatable {
    var phase: FirmwarePhase
    var fraction: Double
    var cancelable: Bool

    var percent: Int {
        if !fraction.isFinite { return 0 }
        return Int((min(1, max(0, fraction)) * 100).rounded(.down))
    }
}

enum FirmwareProgressMath {
    /// One bar over all parts: bytes finished in earlier parts plus bytes done in the current one.
    static func overall(completedBytes: Int, currentBytes: Int, totalBytes: Int) -> Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, max(0, Double(completedBytes + currentBytes) / Double(totalBytes)))
    }
}

enum FirmwareUiState: Equatable {
    case ready
    case running(FirmwareProgress)
    case done(String)
    /// Failed before the device was told to apply anything, or confirmed unchanged by a fresh read.
    case failed(String)
    /// The device restarted locked after the install: the sheet continues into the five-press pairing step.
    case pairing
    /// The package was applied but the new version is not confirmed yet (unknown outcome). Never offers a reinstall.
    case verifying
}

/// Written when the device is told to apply a package, so a relaunch can tell whether the update went through.
struct PendingInstall: Codable, Equatable {
    var releaseId: String
    var toVersion: FirmwareVersion
    var serial: String
    var phase: FirmwarePhase
    var startedAt: Date
    var restartedAt: Date?
    var reported: Bool
    /// Parts whose apply trigger was sent, and the parts in the release. A multi-part release restarts between parts;
    /// while `doneParts < totalParts` the device is expected to be on an intermediate version, not on `toVersion`.
    var doneParts: Int
    var totalParts: Int

    var hasPartsLeft: Bool { return phase == .restarting && doneParts < totalParts }

    init(releaseId: String, toVersion: FirmwareVersion, serial: String, phase: FirmwarePhase,
         startedAt: Date, restartedAt: Date? = nil, reported: Bool = false, doneParts: Int? = nil, totalParts: Int = 1) {
        self.releaseId = releaseId
        self.toVersion = toVersion
        self.serial = serial
        self.phase = phase
        self.startedAt = startedAt
        self.restartedAt = restartedAt
        self.reported = reported
        self.totalParts = totalParts
        self.doneParts = doneParts ?? (phase == .restarting ? totalParts : 0)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        releaseId = try c.decode(String.self, forKey: .releaseId)
        toVersion = try c.decode(FirmwareVersion.self, forKey: .toVersion)
        serial = try c.decode(String.self, forKey: .serial)
        phase = try c.decode(FirmwarePhase.self, forKey: .phase)
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        restartedAt = try c.decodeIfPresent(Date.self, forKey: .restartedAt)
        reported = try c.decodeIfPresent(Bool.self, forKey: .reported) ?? false
        totalParts = try c.decodeIfPresent(Int.self, forKey: .totalParts) ?? 1
        doneParts = try c.decodeIfPresent(Int.self, forKey: .doneParts) ?? (phase == .restarting ? totalParts : 0)
    }
}

enum PendingInstallOutcome: Equatable {
    case updated(FirmwareVersion)
    case notFinished
    case discard
}

enum PendingInstallResolver {
    static let staleAfter: TimeInterval = 24 * 3600
    static let restartGrace: TimeInterval = 10 * 60

    /// nil means "no verdict yet". After E6 the old version is only reported as not finished once, after the grace
    /// period; before E6 was sent the record never outlives its first verdict.
    static func resolve(_ p: PendingInstall, serial: String, deviceVersion: FirmwareVersion?, now: Date) -> PendingInstallOutcome? {
        guard p.serial == serial, let v = deviceVersion else { return nil }
        if v == p.toVersion { return .updated(v) }
        if now.timeIntervalSince(p.startedAt) > staleAfter { return .discard }
        // Between the parts of a multi-part release the device is expected to be on an intermediate version.
        if p.hasPartsLeft { return nil }
        switch p.phase {
        case .downloading:
            return .discard
        case .installing:
            return .notFinished
        case .restarting:
            let since = now.timeIntervalSince(p.restartedAt ?? p.startedAt)
            if since < restartGrace || p.reported { return nil }
            return .notFinished
        }
    }

    /// The record to store after a verdict; nil deletes it.
    static func afterOutcome(_ p: PendingInstall, _ outcome: PendingInstallOutcome) -> PendingInstall? {
        guard outcome == .notFinished, p.phase == .restarting else { return nil }
        var kept = p
        kept.reported = true
        return kept
    }

    /// Whether the record survives the end of an install run. Once E6 was sent only success clears it.
    static func keepsRecordAfterRun(succeeded: Bool, phase: FirmwarePhase?) -> Bool {
        return !succeeded && phase == .restarting
    }
}

/// After E6 the device restarts and its RAM key is gone, so s6a boots locked and drops 24. A reconnect that ends in
/// "needs pairing" therefore means "installed, pair to finish", never a failed install and never a reason to retry.
struct FirmwareNeedsPairing: Error, LocalizedError {
    var errorDescription: String? { "Pair this device to finish the update" }

    static func isNeedsPairing(_ error: Error) -> Bool {
        (error as? FirmwareNeedsPairing) != nil || (error as? CardLockFailure)?.status == .needsPairing
    }
}

enum FirmwareApplyDecision: Equatable {
    case done
    case wait
    case fail
}

enum FirmwareApplyPolicy {
    static let window: TimeInterval = 90
    /// Between parts of a multi-part release.
    static let reconnectWindow: TimeInterval = 120
    /// The device advertises again about 14 s after the apply trigger: poll quickly from the first second.
    static let reconnectPause: UInt64 = 1_000_000_000

    /// After E6 on the last part: the target version ends the wait, an older or unreadable one keeps it going until
    /// the window from the trigger has passed.
    static func decide(reported: FirmwareVersion?, target: FirmwareVersion, elapsed: TimeInterval,
                       window: TimeInterval = FirmwareApplyPolicy.window) -> FirmwareApplyDecision {
        if reported == target { return .done }
        return elapsed >= window ? .fail : .wait
    }
}

/// Splits the package stream into write-sized pieces: every chunk is exactly `chunkSize` bytes except the last one,
/// regardless of how the reads were sized.
struct OTAChunker {
    let chunkSize: Int
    private var buffer = Data()

    init(chunkSize: Int) {
        self.chunkSize = max(1, chunkSize)
    }

    mutating func push(_ data: Data) -> [Data] {
        buffer.append(data)
        var out: [Data] = []
        var start = buffer.startIndex
        while buffer.endIndex - start >= chunkSize {
            out.append(Data(buffer[start..<start + chunkSize]))
            start += chunkSize
        }
        buffer = Data(buffer[start..<buffer.endIndex])
        return out
    }

    mutating func finish() -> Data? {
        defer { buffer = Data() }
        return buffer.isEmpty ? nil : buffer
    }
}

enum FirmwareReply: Equatable {
    case ready
    case notReady(UInt8)
    case verified
    case mismatch
    case unknown(UInt8)

    /// `F6` payload (opcode removed). 01 ready, 00/04 not ready, 02 checksum matches, 03 mismatch.
    static func parse(_ payload: [UInt8]) -> FirmwareReply {
        guard let b = payload.first else { return .unknown(0xFF) }
        switch b {
        case 0x01: return .ready
        case 0x00, 0x04: return .notReady(b)
        case 0x02: return .verified
        case 0x03: return .mismatch
        default: return .unknown(b)
        }
    }
}

extension CardProtocol {
    static let opOtaPrepare: UInt8 = 0xF6
    static let opOtaTrigger: UInt8 = 0xE6

    /// Raw file bytes go here, with response.
    static var otaDataCharacteristic: String { return char(5) }
    static let otaMaxChunk = 500

    static func encodeOtaPrepare(target: OtaTarget, md5: [UInt8]) throws -> [UInt8] {
        guard md5.count == 16 else { throw ForbiddenCommand("firmware checksum must be 16 bytes") }
        return [opOtaPrepare, target.prepareSelector] + md5
    }

    static func encodeOtaFinalize() -> [UInt8] { return [opOtaPrepare, 0x02] }

    static func encodeOtaTrigger(target: OtaTarget) -> [UInt8] { return [opOtaTrigger, target.triggerSelector] }

    static func otaChunkSize(maxWriteWithResponse: Int) -> Int {
        return max(1, min(otaMaxChunk, maxWriteWithResponse))
    }
}

/// Size, SHA-256 and MD5 of a downloaded package, checked before it is ever used.
enum FirmwareFileCheck {
    static func verify(_ url: URL, part: FirmwarePart) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        var sha = SHA256Hasher()
        var md5 = MD5Hasher()
        var total = 0
        while true {
            let chunk: Data?
            do { chunk = try handle.read(upToCount: 256 * 1024) } catch { return false }
            guard let c = chunk, !c.isEmpty else { break }
            total += c.count
            if total > part.size { return false }
            sha.update(c)
            md5.update(c)
        }
        guard total == part.size else { return false }
        let shaHex = SHA256Hasher.hex(sha.finalize())
        let md5Hex = md5.finalize().map { String(format: "%02x", Int($0)) }.joined()
        return shaHex == part.sha256.lowercased() && md5Hex == part.md5.lowercased()
    }
}

enum FirmwareFailureText {
    static let fallback = "Update failed"

    /// One line for the Failed state; a dropped link reads the same wherever it was noticed.
    static func make(_ message: String) -> String {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return fallback }
        if text == "The device disconnected" || text.hasPrefix("Connection lost") { return "Connection to device lost" }
        return text
    }
}


/// What the install sheet puts in its one-line slot, in `FirmwarePolicy.preflight` order, and whether Install is enabled.
enum FirmwareSlot: Equatable {
    /// No device snapshot yet.
    case checking
    /// The last device read failed.
    case readFailed
    case blocker(FirmwareBlocker)
    case clear

    var text: String? {
        switch self {
        case .checking: return "Checking device…"
        case .readFailed: return "Keep the device nearby."
        case .blocker(let b): return b.text
        case .clear: return nil
        }
    }

    var installEnabled: Bool { return self == .clear }

    static func resolve(hasSnapshot: Bool, readFailed: Bool, blockers: [FirmwareBlocker]) -> FirmwareSlot {
        if readFailed { return .readFailed }
        if !hasSnapshot { return .checking }
        if let first = blockers.first { return .blocker(first) }
        return .clear
    }
}

enum FirmwareContinuation {
    /// The device restarted after the apply trigger and is locked: installed, pair to finish.
    /// Only within the restart grace period, so an unrelated lock much later never reads as "Update installed".
    static func isAwaitingPairing(pending: PendingInstall?, serial: String, now: Date) -> Bool {
        guard let p = pending, p.serial == serial, p.phase == .restarting else { return false }
        let since = now.timeIntervalSince(p.restartedAt ?? p.startedAt)
        return since >= 0 && since < PendingInstallResolver.restartGrace
    }

    /// Whether a failure may say "Your device is still on v…" and offer Try again. After the apply trigger the
    /// outcome is unknown until a fresh read, so neither is allowed.
    static func failureIsSafe(pendingPhase: FirmwarePhase?) -> Bool {
        return pendingPhase != .restarting
    }
}


struct FirmwarePrepareFailure: Error, LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { return message }

    static let usb = FirmwarePrepareFailure(message: "Couldn't turn off USB disk mode.")
    static let wifi = FirmwarePrepareFailure(message: "Couldn't turn off the device's Wi-Fi.")
}

/// Switches USB-disk mode (`E4 00`) and Wi-Fi (`F3 00`) off before an install, then re-queries (`E4` / `F3`) and
/// requires the answer to be `00`. No screen of its own: it is part of the "Installing" start.
struct FirmwarePrepare {
    /// Reply payload (opcode removed), nil when the device did not answer.
    var send: (_ frame: [UInt8], _ reply: UInt8) async throws -> [UInt8]?
    var log: (String) -> Void = { _ in }

    func run(usbOn: Bool, wifiOn: Bool) async throws {
        if usbOn { try await switchOff(op: CardProtocol.opUsbMode, name: "USB disk mode", failure: .usb) }
        if wifiOn { try await switchOff(op: CardProtocol.opWifiMode, name: "Wi-Fi", failure: .wifi) }
    }

    private func switchOff(op: UInt8, name: String, failure: FirmwarePrepareFailure) async throws {
        log("Firmware: \(name) is on, switching it off")
        _ = try await send(CardProtocol.encodeSwitchOff(op), op)
        let state = try await send(CardProtocol.encodeSwitchQuery(op), op)
        guard state == [0x00] else {
            log("Firmware: \(name) still on or no answer (\(state.map { CardProtocol.hex($0) } ?? "no reply"))")
            throw failure
        }
        log("Firmware: \(name) is off")
    }
}

extension CardProtocol {
    static let opUsbMode: UInt8 = 0xE4
    static let opWifiMode: UInt8 = 0xF3

    /// `E4 00` / `F3 00`: switch the mode off.
    static func encodeSwitchOff(_ op: UInt8) -> [UInt8] { return [op, 0x00] }
    /// `E4` / `F3` alone: read the mode back (`00` = off).
    static func encodeSwitchQuery(_ op: UInt8) -> [UInt8] { return [op] }
}
