import Foundation

/// Live audio: the card streams Opus in 80-byte packets, the phone forwards whole packets to the server over a WebSocket.
/// Everything here is pure so it can be tested without a device or a socket.
enum LiveAudio {
    static let packetBytes = 80
    static let minMTU = 83                       // 80-byte packet + 3 bytes ATT header
    static let maxPacketsPerFrame = 500
    static let resumeWindow: TimeInterval = 60
    static let silenceEnd: TimeInterval = 10      // no packets for this long: the recording is over
    static let sampleRate = 16000
    static let channels = 2
    static let frameMs = 20
    static let opRecordMode: UInt8 = 0x0D
    /// Realtime mode is `0D 11`. `0D 10` left the card's firmware stuck on hardware (vendor commands stopped answering
    /// until a physical reset) and must never be sent.
    static let modeStream: UInt8 = 0x11
    static let forbiddenMode: UInt8 = 0x10
    /// Live audio stays off until mode 11 is verified on hardware: the toggle is greyed out, the stored setting is forced
    /// off and no record-mode frame is ever sent. The streamer code is kept.
    static let available = false
    static let modeLocal: UInt8 = 0x01
    static let endpointPath = ["v1", "phone", "live"]
}

/// Packets can be split anywhere across notifications. Only whole packets leave; the remainder is carried.
struct LivePacketAssembler {
    private(set) var carry: [UInt8] = []

    var pendingBytes: Int { return carry.count }

    mutating func push(_ bytes: [UInt8]) -> [[UInt8]] {
        carry.append(contentsOf: bytes)
        var out: [[UInt8]] = []
        var i = 0
        while carry.count - i >= LiveAudio.packetBytes {
            out.append(Array(carry[i..<(i + LiveAudio.packetBytes)]))
            i += LiveAudio.packetBytes
        }
        if i > 0 { carry.removeFirst(i) }
        return out
    }

    /// A new recording starts on a packet boundary: whatever was left of the previous one is dropped, never forwarded.
    mutating func reset() { carry.removeAll() }
}

enum LiveFrame {
    /// `u32 BE seq` + 1..500 whole packets, or nil for nothing to send. Larger lists are split by `frames`.
    static func encode(seq: UInt32, packets: [[UInt8]]) -> [UInt8]? {
        guard !packets.isEmpty, packets.count <= LiveAudio.maxPacketsPerFrame,
              packets.allSatisfy({ $0.count == LiveAudio.packetBytes }) else { return nil }
        var out: [UInt8] = [UInt8(seq >> 24 & 0xFF), UInt8(seq >> 16 & 0xFF), UInt8(seq >> 8 & 0xFF), UInt8(seq & 0xFF)]
        for p in packets { out.append(contentsOf: p) }
        return out
    }

    static func frames(firstSeq: UInt32, packets: [[UInt8]]) -> [[UInt8]] {
        var out: [[UInt8]] = []
        var seq = firstSeq
        var i = 0
        while i < packets.count {
            let part = Array(packets[i..<min(packets.count, i + LiveAudio.maxPacketsPerFrame)])
            if let f = encode(seq: seq, packets: part) { out.append(f) }
            seq &+= UInt32(part.count)
            i += part.count
        }
        return out
    }
}

/// The JSON text frames of the phone protocol.
enum LiveMessages {
    private static func json(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }

    static func recordingName(for date: Date, calendar: Calendar = RecordingName.deviceCalendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d%02d%02d_%02d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0,
                      c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    static func startedAt(_ date: Date, timeZone: TimeZone = .current) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = timeZone
        return f.string(from: date)
    }

    /// `call` is the object of the upload header and may only be present once the call has ended (the server validates it).
    static func start(sessionID: String, serial: String, startedAt date: Date, call: [String: Any]?,
                      timeZone: TimeZone = .current, calendar: Calendar = RecordingName.deviceCalendar) -> String {
        var o: [String: Any] = [
            "type": "start", "session_id": sessionID, "device_serial": serial,
            "started_at": startedAt(date, timeZone: timeZone), "codec": "opus",
            "sample_rate": LiveAudio.sampleRate, "channels": LiveAudio.channels,
            "frame_ms": LiveAudio.frameMs, "packet_bytes": LiveAudio.packetBytes,
            "recording_name": recordingName(for: date, calendar: calendar),
        ]
        if let call = call { o["call"] = call }
        return json(o)
    }

    static func meta(call: [String: Any]?, cardFilename: String? = nil) -> String {
        var o: [String: Any] = ["type": "meta"]
        if let call = call { o["call"] = call }
        if let n = cardFilename { o["card_filename"] = n }
        return json(o)
    }

    static func end(reason: String, call: [String: Any]?) -> String {
        var o: [String: Any] = ["type": "end", "reason": reason]
        if let call = call { o["call"] = call }
        return json(o)
    }

    /// The call object from `CallInfo.headerValue()`; nil until the call ended.
    static func callObject(_ info: CallInfo?) -> [String: Any]? {
        guard let raw = info?.headerValue(), let data = raw.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// `ready` reply: where the stream continues.
    struct Ready: Equatable {
        var resumed: Bool
        var nextSeq: UInt32
        var recordingName: String?
    }

    static func parseReady(_ text: String) -> Ready? {
        guard let d = text.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              (o["type"] as? String) == "ready",
              let next = (o["next_seq"] as? NSNumber)?.uint32Value else { return nil }
        return Ready(resumed: (o["resumed"] as? Bool) ?? false, nextSeq: next, recordingName: o["recording_name"] as? String)
    }

    static func parseError(_ text: String) -> String? {
        guard let d = text.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              (o["type"] as? String) == "error" else { return nil }
        return o["code"] as? String
    }
}

/// One live session as the phone sees it: the id, the next packet number and whether a dropped connection may still resume.
struct LiveSessionState: Equatable {
    let id: String
    let startedAt: Date
    private(set) var nextSeq: UInt32 = 0
    private(set) var lastConnected: Date
    private(set) var connected = false
    private(set) var ended = false
    private(set) var recordingName: String?

    init(id: String = UUID().uuidString.lowercased(), startedAt: Date) {
        self.id = id
        self.startedAt = startedAt
        self.lastConnected = startedAt
    }

    /// Every packet the card delivers gets the next number whether or not the socket could take it, so a gap on the
    /// server is exactly the audio that was lost. Returns the first seq of the batch.
    mutating func take(_ count: Int) -> UInt32 {
        let first = nextSeq
        nextSeq &+= UInt32(count)
        return first
    }

    mutating func markConnected(at: Date, serverNextSeq: UInt32?, name: String?) {
        connected = true
        lastConnected = at
        if let n = name { recordingName = n }
        _ = serverNextSeq   // the phone keeps its own counter: packets lost meanwhile are the gap
    }

    mutating func markDisconnected(at: Date) {
        if connected { lastConnected = at }
        connected = false
    }

    mutating func markEnded() { ended = true }

    /// A dropped session resumes with the same id only within 60 s of the connection loss.
    func canResume(now: Date) -> Bool {
        return !ended && now.timeIntervalSince(lastConnected) < LiveAudio.resumeWindow
    }
}

enum LiveReconnect {
    static func delay(attempt: Int) -> TimeInterval { return min(5, pow(2, Double(max(0, attempt - 1)))) }
}

/// What to do with the card's recording mode (0D). Volatile on the card: it resets to local on every disconnect.
enum RecordModeFrame {
    static func frame(stream: Bool) -> [UInt8] { return [LiveAudio.opRecordMode, stream ? LiveAudio.modeStream : LiveAudio.modeLocal] }

    /// Reply `0D <mode> 01` (opcode removed): the card echoes the mode and 01 for success.
    static func confirmed(reply: [UInt8]?, stream: Bool) -> Bool {
        guard let r = reply, r.count >= 2 else { return false }
        return r[0] == (stream ? LiveAudio.modeStream : LiveAudio.modeLocal) && r[1] == 0x01
    }

    enum Action: Equatable {
        case none
        case setStream
        case setLocal
        /// A recording is running: the card only takes a mode change while idle.
        case deferred
    }

    /// `streamModeSet`: this connection already put the card into stream mode.
    static func action(enabled requested: Bool, streamModeSet: Bool, recording: Bool, available: Bool = LiveAudio.available) -> Action {
        let enabled = requested && available
        if enabled == streamModeSet { return .none }
        if recording { return .deferred }
        return enabled ? .setStream : .setLocal
    }
}

enum LiveEndReason {
    static let stopped = "stopped"
    static let linkLost = "link_lost"
    static let silence = "stopped"
}

/// Packets that arrive while no session is open start one; a long silence ends it.
enum LiveSilencePolicy {
    static func isOver(lastPacket: Date?, now: Date) -> Bool {
        guard let last = lastPacket else { return false }
        return now.timeIntervalSince(last) >= LiveAudio.silenceEnd
    }
}

/// What follows a stopped call recording. A streamed recording has no file on the device: nothing to delete there, no
/// call-metadata archive keyed by a card file name, and no download to start.
struct LiveStopPlan: Equatable {
    var deleteOnDevice: Bool
    var archive: Bool
    var syncAfter: Bool

    static func make(streamed: Bool, wantsDelete: Bool) -> LiveStopPlan {
        if streamed { return LiveStopPlan(deleteOnDevice: false, archive: false, syncAfter: false) }
        return LiveStopPlan(deleteOnDevice: wantsDelete, archive: true, syncAfter: true)
    }
}
