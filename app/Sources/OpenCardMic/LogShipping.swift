import Foundation

/// Opt-in diagnostic log sharing: the new log lines go to the user's own OpenCardMic server (POST /v1/phone/logs),
/// gzip-compressed, incrementally, in bounded batches. Pure rules live here; the transport is `LogShipper`.
enum LogShipping {
    static let maxBatchBytes = 128 * 1024
    static let interval: TimeInterval = 300
    static let retryAfterFailure: TimeInterval = 120
    static let settingKey = "diag.shareLogs"
    static let cursorKey = "diag.shippedLogID"
    static let fileCursorKey = "diag.logFileCursor"
    static let installKey = "diag.installID"
    static let uploadLinePrefix = "Log upload"

    struct Batch: Equatable {
        var text: String
        var lastID: Int
        var lines: Int
    }

    /// The lines after `lastID`, oldest first, up to `maxBytes`. Lines the bounded buffer dropped before they could be
    /// shipped are reported with one marker line. The shipper's own status lines are not shipped on their own.
    static func nextBatch(entries: [LogEntry], after lastID: Int, maxBytes: Int = maxBatchBytes) -> Batch? {
        let fresh = entries.filter { $0.id > lastID }
        guard !fresh.isEmpty else { return nil }
        var out: [String] = []
        var bytes = 0
        var last = lastID
        var realLines = 0
        if lastID > 0, let first = fresh.first, first.id > lastID + 1 {
            out.append("# \(first.id - lastID - 1) line(s) were dropped from the phone's log before they could be sent")
        }
        for e in fresh {
            let cost = e.text.utf8.count + 1
            if bytes + cost > maxBytes && realLines > 0 { break }
            out.append(e.text)
            bytes += cost
            last = e.id
            realLines += 1
        }
        let meaningful = fresh.prefix(realLines).contains { !isShipperLine($0.text) }
        guard meaningful else { return nil }
        return Batch(text: out.joined(separator: "\n") + "\n", lastID: last, lines: realLines)
    }

    static func isShipperLine(_ text: String) -> Bool {
        let body = text.drop { $0 != " " }.dropFirst()
        return body.hasPrefix(uploadLinePrefix + ":") || body.hasPrefix(uploadLinePrefix + " failed")
    }

    /// The batch with everything secret removed: the app's redaction plus the exact server token and any `?token=`-style
    /// query. Applied again at upload time, on top of the redaction at logging time.
    static func redacted(_ text: String, secrets: [String]) -> String {
        var out = LogRedactor.redact(text)
        for s in secrets where s.count >= 6 {
            out = out.replacingOccurrences(of: s, with: "[redacted]")
        }
        return out
    }

    static func shouldAttempt(enabled: Bool, configured: Bool, lastAttempt: Date?, lastFailed: Bool, now: Date, force: Bool,
                              spacing: TimeInterval = 60) -> Bool {
        guard enabled || force, configured else { return false }
        if force { return true }
        guard let last = lastAttempt else { return true }
        if now < last { return true }
        return now.timeIntervalSince(last) >= (lastFailed ? max(retryAfterFailure, spacing) : spacing)
    }

    static func headers(install: String, appVersion: String, serials: [String], token: String) -> [String: String] {
        var h = ["Authorization": "Bearer \(token)", "Content-Encoding": "gzip", "Content-Type": "text/plain; charset=utf-8",
                 "X-OCM-Install": install, "X-OCM-App-Version": appVersion]
        let clean = serials.filter { !$0.isEmpty }
        if !clean.isEmpty { h["X-OCM-Serials"] = clean.joined(separator: ",") }
        return h
    }
}

/// A gzip container (RFC 1952) around a deflate stream. On Apple platforms the stream comes from the Compression
/// framework; elsewhere (the Linux tests) it is stored blocks, which every gzip reader accepts.
enum Gzip {
    static func crc32(_ data: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in data {
            crc = table[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8)
        }
        return ~crc
    }

    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func wrap(deflated: [UInt8], original: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xFF]
        out += deflated
        let crc = crc32(original)
        let size = UInt32(truncatingIfNeeded: original.count)
        for shift in stride(from: 0, to: 32, by: 8) { out.append(UInt8((crc >> UInt32(shift)) & 0xFF)) }
        for shift in stride(from: 0, to: 32, by: 8) { out.append(UInt8((size >> UInt32(shift)) & 0xFF)) }
        return out
    }

    /// Deflate "stored" blocks (no compression), at most 65535 bytes each.
    static func storedDeflate(_ data: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var i = 0
        if data.isEmpty { return [0x01, 0x00, 0x00, 0xFF, 0xFF] }
        while i < data.count {
            let n = min(65535, data.count - i)
            let final: UInt8 = i + n >= data.count ? 1 : 0
            out += [final, UInt8(n & 0xFF), UInt8(n >> 8), UInt8(~n & 0xFF), UInt8((~n >> 8) & 0xFF)]
            out += data[i..<(i + n)]
            i += n
        }
        return out
    }

    static func compress(_ text: String) -> Data {
        let bytes = Array(text.utf8)
        return Data(wrap(deflated: deflate(bytes), original: bytes))
    }
}
