import Foundation

/// Thrown by `CardProtocol.validate` for any command that is not allowlisted.
struct ForbiddenCommand: Error, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

struct FileEntry: Equatable {
    let index: Int
    let durationS: Int
    let name: String
    let size: Int?

    /// Fallback when the card does not report a size: duration * 4000.
    var estimatedSize: Int { durationS * 4000 }
}

struct FileListPage {
    let count: Int
    var entries: [FileEntry]
    var truncated: Bool
}

struct DeviceInfo {
    let wifiOn: Bool
    let usbOn: Bool
    let recState: Int
    let battery: Int
    let charging: Int
    let tailText: String
    let version: String?

    var storage: StorageInfo? { return CardProtocol.parseStorage(deviceInfoTail: tailText) }

    /// 1 = on charger; 2 / 0 = off charger (PROTOCOL.md §4 op 24).
    var isCharging: Bool { charging == 1 }
}

/// Device storage in KB (as reported by the device): used and total.
struct StorageInfo: Equatable, Codable {
    let usedKB: Int
    let totalKB: Int

    var freeKB: Int { return totalKB - usedKB }
    var freeFraction: Double { return totalKB > 0 ? Double(freeKB) / Double(totalKB) : 0 }
    /// Warn styling below 10% free.
    var isLow: Bool { return freeFraction < 0.10 }

    init?(usedKB: Int, totalKB: Int) {
        guard usedKB >= 0, totalKB > 0, usedKB <= totalKB else { return nil }
        self.usedKB = usedKB
        self.totalKB = totalKB
    }

    /// "used/total" in KB, digits only (at most 12 digits each).
    static func parse(text: String) -> StorageInfo? {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        func num(_ p: Substring) -> Int? {
            let t = p.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty, t.utf8.count <= 12, t.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
            return Int(t)
        }
        guard let u = num(parts[0]), let t = num(parts[1]) else { return nil }
        return StorageInfo(usedKB: u, totalKB: t)
    }
}

struct Advertised: Equatable {
    let clientId: String
    let serial: String
    /// Rebranded cards on the same module may use their own 8-char clientId,
    /// so any alphanumeric clientId with a serial is accepted, not only the known ones.
    var known: Bool {
        if CardProtocol.knownClientIds.contains(clientId) { return true }
        let alnum = { (s: String) in !s.isEmpty && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } }
        return clientId.count == 8 && alnum(clientId) && serial.count >= 8 && alnum(serial)
    }
}

/// Pure protocol helpers (no CoreBluetooth). All frames are `[UInt8]`; parsers take
/// the payload, i.e. the notification with the leading opcode byte already removed.
enum CardProtocol {
    static let serviceUUID = "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"

    /// 2 = notify (responses), 3 = write (commands), 4 = live stream, 6 = file bytes, 7 = log.
    static func char(_ n: Int) -> String {
        return "6E40000\(n)-B5A3-F393-E0A9-E50E24DCCA9E"
    }

    static let knownClientIds = ["dNCPdSgm", "SZDJiang"]

    static let opRecordState: UInt8 = 0x00
    static let opList: UInt8 = 0x03
    static let opFetch: UInt8 = 0x04
    static let opChannel: UInt8 = 0x0A
    static let opBind: UInt8 = 0x0B
    static let opDeviceInfo: UInt8 = 0x24
    static let opStorage: UInt8 = 0xE8
    static let opBattery: UInt8 = 0xE1
    static let opRtc: UInt8 = 0xE5
    /// Firmware s7a: haptics mask (bit0 vibrate on record start, bit1 on stop) and the capability query.
    static let opHaptics: UInt8 = 0xB0
    static let opCapability: UInt8 = 0xB3
    /// Record mode: `0D 01` records locally, `0D 11` streams in realtime. `0D 10` is never sent (it hangs the firmware).
    static let opRecordMode: UInt8 = LiveAudio.opRecordMode
    /// Firmware s9a: reads the RTC back (reply `B6 e3 e2 e1 e0`).
    static let opRtcRead: UInt8 = 0xB6

    static let pageSize = 10

    // MARK: SAFETY - the single choke point for every outgoing command

    // This client only READS from the card. Several opcodes are destructive or
    // irreversible: 05 (delete a recording), 06 (rename), 01/02 (start/stop recording),
    // 09 (reboot), 0B 00 (unbind) and E9 (factory reset / wipe files). Everything that is not explicitly listed
    // below throws ForbiddenCommand. `CardSession.send` calls `validate` before EVERY write to characteristic
    // 6e400003. The only other write is the firmware installer's file data to 6e400005, through its own CardSession API.
    //
    // Allowlist: B1 <id> [ms] | B2 <colour> <mode> <ticks> | B7 | B8 [0..2] | 0E | AF 52 42 (firmware scope) | 0D <01|11> | B0 [mask 00..03] | B3 | B6 | B4 [0 | 3..60 | 3..60 04] | 0B 01 | E5 <4 bytes> | 03 | 04 <len><name> | 0A 00 | 24 | E1 | E8 (read-only storage query)
    // Opcodes 01 (payload 00 00 only) and 02 (stop `02 00` only) are allowed only with scope `.recording`, used by the call
    // recorder and the Diagnostics test buttons. Opcode 05 is allowed only with scope `.cleanup`, only for a
    // name matching YYYYMMDD_HHMMSS.asr, and only from the delete-after-backup path. The firmware update commands are
    // allowed only with scope `.firmware`, used by the installer API in CardSession alone: F6 <00|01|04> <16 MD5 bytes>,
    // F6 02 and E6 <01|02|03>, plus the pre-install switch-offs E4 / E4 00 (USB disk mode) and F3 / F3 00 (Wi-Fi), query and off only. The lock opcodes A5 <32-byte key>, A6 and A7 <32-byte HMAC> are allowed only with scope `.lock`, used by the unlock step in
    // CardSession alone; A3 (read-only counters) is allowed with an empty payload. Everything else stays forbidden.
    @discardableResult
    static func validate(_ frame: [UInt8], scope: CommandScope = .read, cueMask: UInt8 = 0) throws -> [UInt8] {
        guard let op = frame.first else {
            throw ForbiddenCommand("empty command")
        }
        let payload = Array(frame.dropFirst())
        let ok: Bool
        switch op {
        case opBind:
            ok = payload == [0x01]
        case opRtc:
            ok = payload.count == 4
        case opList:
            ok = payload.isEmpty
        case opFetch:
            ok = payload.count >= 2 && Int(payload[0]) == payload.count - 1
        case opChannel:
            ok = payload == [0x00]
        case opDeviceInfo:
            ok = payload.isEmpty
        case opBattery:
            ok = payload.isEmpty
        case opStorage:
            ok = payload.isEmpty
        case opStartRecord:
            ok = scope == .recording && payload == [0x00, 0x00]
        case opRecordControl:
            ok = scope == .recording && payload == [0x00]
        case opOtaPrepare:
            ok = scope == .firmware
                && ((payload.count == 17 && [0x00, 0x01, 0x04].contains(payload[0])) || payload == [0x02])
        case opOtaTrigger:
            ok = scope == .firmware && payload.count == 1 && [0x01, 0x02, 0x03].contains(payload[0])
        case opHaptics:
            // B0 queries (no payload) or sets the 2-bit mask. Only bits 0 and 1 exist.
            ok = payload.isEmpty || (payload.count == 1 && payload[0] <= 0x03)
        case CardCue.opVibrate, CardCue.opLed:
            // Card cues: B1 <id> [ms hi lo], B2 <colour> <mode> <ticks>, range-checked by CardCueFrameCheck; B2 modes 3-4 and B1 id 4 only with the matching B3 cue bit.
            ok = CardCueFrameCheck.isValid(frame, cueMask: cueMask)
        case opCapability, opRtcRead, CardDiag.op:
            ok = payload.isEmpty
        case CardDiagPages.op:
            ok = payload.isEmpty || (payload.count == 1 && (CardDiagPages.pages.contains(payload[0]) || payload[0] == CardDiagPages.otaPage))
        case DeviceRestart.opRestart:
            // Restart: exactly `AF 52 42`, only from the firmware installer's scope (an unlocked link, user-confirmed).
            ok = scope == .firmware && payload == DeviceRestart.magic
        case RecordModeRecovery.opQuery:
            ok = payload.isEmpty
        case opRecordMode:
            ok = payload == [LiveAudio.modeLocal] || payload == [LiveAudio.modeStream]
        case HeartbeatProtocol.opInterval:
            // B4 queries (no payload) or sets the beat interval in seconds: 0 = off, 3...60. The card reads the length
            // exactly: `B4 <secs> 04` (T1 hrtimer) is the only 3-byte form; flag 02 (keep-awake) and longer frames never go out.
            ok = payload.isEmpty
                || (payload.count == 1 && (payload[0] == 0 || HeartbeatInterval.range.contains(Int(payload[0]))))
                || (payload.count == 2 && payload[1] == HeartbeatProtocol.flagT1 && HeartbeatInterval.range.contains(Int(payload[0])))
        case opUsbMode, opWifiMode:
            ok = scope == .firmware && (payload.isEmpty || payload == [0x00])
        case CardLock.opDiagnostics:
            ok = payload.isEmpty
        case CardLock.opPairStatus:
            ok = payload.isEmpty
        case CardLock.opProvision:
            ok = scope == .lock && payload.count == CardLock.keyLength
        case CardLock.opChallenge:
            ok = scope == .lock && payload.isEmpty
        case CardLock.opAuth:
            ok = scope == .lock && payload.count == CardLock.macLength
        case opDelete:
            ok = scope == .cleanup && payload.count >= 2 && Int(payload[0]) == payload.count - 1
                && RecordingFilename.isValid(String(decoding: payload.dropFirst(), as: UTF8.self))
        default:
            throw ForbiddenCommand(String(format: "opcode 0x%02X is not on the allowlist", Int(op)))
        }
        if !ok {
            throw ForbiddenCommand("opcode \(hex([op])) with payload \(hex(payload)) is not allowed")
        }
        return frame
    }

    // MARK: Encoders

    static func encodeBind() -> [UInt8] { return [opBind, 0x01] }

    /// The firmware names recordings with its RTC rendered as UTC+8, whatever epoch it gets (verified live
    /// 1 Dec 2026: epoch 16:06:33 UTC produced 20261202_000633.asr). Shift the epoch so file names come out in
    /// the phone's local wall-clock time.
    static let deviceClockOffset = 8 * 3600

    /// `localClock` (firmware s9a and later, B3 caps bit4): the RTC holds exactly what E5 sends, so the epoch is the
    /// local wall time with no shift. Stock and older firmware keep the -8 h pre-shift.
    static func deviceRtcEpoch(now: Date, timeZone: TimeZone, localClock: Bool = false) -> UInt32 {
        let local = Int(now.timeIntervalSince1970) + timeZone.secondsFromGMT(for: now)
        return UInt32(clamping: max(0, localClock ? local : local - deviceClockOffset))
    }

    /// `B6` reply payload (opcode removed): the RTC as a big-endian epoch, like E5.
    static func parseRtc(_ payload: [UInt8]?) -> UInt32? {
        guard let p = payload, p.count >= 4 else { return nil }
        return p[0...3].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    static func encodeRtc(_ epoch: UInt32) -> [UInt8] {
        let b0 = UInt8((epoch >> 24) & 0xFF)
        let b1 = UInt8((epoch >> 16) & 0xFF)
        let b2 = UInt8((epoch >> 8) & 0xFF)
        let b3 = UInt8(epoch & 0xFF)
        return [opRtc, b0, b1, b2, b3]
    }

    static func encodeList() -> [UInt8] { return [opList] }

    static func encodeChannelBle() -> [UInt8] { return [opChannel, 0x00] }

    static func encodeSimple(_ opcode: UInt8) -> [UInt8] { return [opcode] }

    static func encodeFetch(_ name: String) throws -> [UInt8] {
        let raw = Array(name.utf8)
        if raw.isEmpty || raw.count > 255 {
            throw ForbiddenCommand("file name must be 1..255 bytes")
        }
        return [opFetch, UInt8(raw.count)] + raw
    }

    // MARK: Parsers

    static func parseFileListPage(_ payload: [UInt8]) -> FileListPage {
        if payload.isEmpty {
            return FileListPage(count: 0, entries: [], truncated: true)
        }
        let count = Int(payload[0])
        var pos = 1
        var entries: [FileEntry] = []
        var truncated = false
        for _ in 0..<count {
            if pos + 4 > payload.count {
                truncated = true
                break
            }
            let index = Int(payload[pos])
            let hi = Int(payload[pos + 1])
            let lo = Int(payload[pos + 2])
            let dur = (hi << 8) | lo
            let nlen = Int(payload[pos + 3])
            pos += 4
            if pos + nlen > payload.count {
                truncated = true
                break
            }
            let raw = Array(payload[pos..<(pos + nlen)])
            pos += nlen
            var size: Int? = nil
            if pos + 4 <= payload.count {
                let a = Int(payload[pos]) << 24
                let b = Int(payload[pos + 1]) << 16
                let c = Int(payload[pos + 2]) << 8
                let d = Int(payload[pos + 3])
                size = a | b | c | d
                pos += 4
            } else {
                truncated = true
            }
            let name = String(decoding: raw, as: UTF8.self)
            entries.append(FileEntry(index: index, durationS: dur, name: name, size: size))
            if truncated { break }
        }
        return FileListPage(count: count, entries: entries, truncated: truncated)
    }

    /// 0x24: 7 fixed bytes [wifiOn][usbOn][recState][batt%][charging][micMain][micMcu], then ASCII.
    static func parseDeviceInfo(_ payload: [UInt8]) -> DeviceInfo? {
        if payload.count < 7 { return nil }
        let tailBytes = Array(payload[7...])
        let text = String(decoding: tailBytes, as: UTF8.self)
            .replacingOccurrences(of: "\u{0}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var version: String? = nil
        if let r = text.range(of: "[vV][0-9]{2}\\.[0-9]{2}\\.[0-9]{2}", options: .regularExpression) {
            version = String(text[r])
        }
        return DeviceInfo(wifiOn: payload[0] != 0,
                          usbOn: payload[1] != 0,
                          recState: Int(payload[2]),
                          battery: Int(payload[3]),
                          charging: Int(payload[4]),
                          tailText: text,
                          version: version)
    }

    /// E8 reply payload (opcode removed): `[strLen][fileCount][ASCII "usedKB/totalKB"]`. A wrong strLen is
    /// tolerated by reading to the end of the payload; anything unparsable gives nil.
    static func parseStorage(_ payload: [UInt8]) -> StorageInfo? {
        guard payload.count >= 3 else { return nil }
        let declared = Int(payload[0])
        let end = (declared > 0 && 2 + declared <= payload.count) ? 2 + declared : payload.count
        let raw = Array(payload[2..<end]).filter { $0 != 0 }
        guard raw.allSatisfy({ $0 < 0x80 }) else { return nil }
        return StorageInfo.parse(text: String(decoding: raw, as: UTF8.self))
    }

    /// Fallback from the 0x24 tail `<version><usedKB>/<totalKB>`, e.g. "v19.29.26224/60802528".
    static func parseStorage(deviceInfoTail text: String) -> StorageInfo? {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if let r = rest.range(of: "^[vV][0-9]{2}\\.[0-9]{2}\\.[0-9]{2}", options: .regularExpression) {
            rest = rest[r.upperBound...]
        }
        return StorageInfo.parse(text: String(rest))
    }

    /// `FF AA <len u16 LE> <ASCII>` button/tag frame -> its text, else nil.
    static func parseButtonFrame(_ data: [UInt8]) -> String? {
        if data.count < 4 || data[0] != 0xFF || data[1] != 0xAA { return nil }
        let n = Int(data[2]) | (Int(data[3]) << 8)
        let end = min(data.count, 4 + n)
        return String(decoding: Array(data[4..<end]), as: UTF8.self)
    }

    /// iOS `kCBAdvDataManufacturerData` starts with the 2 company-id bytes, which for this
    /// card are the first 2 ASCII chars, so the whole blob decodes as ASCII:
    /// chars 0..7 = clientId, chars 8..23 = serial.
    static func decodeManufacturer(_ data: [UInt8]) -> Advertised? {
        if data.count < 8 { return nil }
        for b in data where b >= 0x80 { return nil }
        let chars: [Character] = data.map { Character(UnicodeScalar($0)) }
        let clientId = String(chars[0..<8])
        let serialEnd = min(24, chars.count)
        let serial = String(chars[8..<serialEnd])
        return Advertised(clientId: clientId, serial: serial)
    }

    // MARK: Formatting

    static func hex(_ bytes: [UInt8]) -> String {
        if bytes.isEmpty { return "<empty>" }
        return bytes.map { String(format: "%02x", Int($0)) }.joined(separator: " ")
    }

    static func formatDuration(_ seconds: Int) -> String {
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
