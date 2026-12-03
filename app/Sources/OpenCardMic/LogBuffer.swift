import Foundation

struct LogEntry: Identifiable, Equatable {
    let id: Int
    let text: String
}

enum LogRedactor {
    /// Exact secrets known to the app (the server token). Replaced first, before any truncation, in every spelling.
    static var secrets: [String] = []

    private static let patterns: [(NSRegularExpression, String)] = {
        let specs: [(String, String)] = [
            ("(?im)(\\bauthorization[\\\"']?[ \\t]*[:=][ \\t]*).*$", "$1[redacted]"),
            ("(?i)(bearer\\s+)[A-Za-z0-9._~+/=%-]+", "$1[redacted]"),
            ("(?i)(basic\\s+)[A-Za-z0-9+/=_-]{6,}", "$1[redacted]"),
            ("(?i)\\b([A-Za-z0-9_-]{0,30}(?:token|key|secret|password|passwd|pwd)[\\\"']?[ \\t]*[=:][ \\t]*[\\\"']?)[^\\s&\\\"',;}]+", "$1[redacted]"),
            ("(?i)(://)[^/\\s:@]+:[^/\\s@]*@", "$1[redacted]@")
        ]
        return specs.compactMap { spec in
            (try? NSRegularExpression(pattern: spec.0)).map { ($0, spec.1) }
        }
    }()

    private static func apply(_ text: String) -> String {
        var out = text
        for (re, template) in patterns {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = re.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: template)
        }
        return out
    }

    static func redact(_ text: String) -> String {
        var out = text
        for secret in secrets where secret.count >= 6 {
            for spelling in spellings(of: secret) { out = out.replacingOccurrences(of: spelling, with: "[redacted]") }
        }
        out = apply(out)
        // Percent-encoded names, values or whole setup URIs: if the decoded text would be redacted, the line is dropped.
        if out.contains("%"), let decoded = out.removingPercentEncoding, decoded != out,
           apply(decoded) != decoded || secrets.contains(where: { $0.count >= 6 && decoded.contains($0) }) {
            return "[redacted: encoded credential]"
        }
        return out
    }

    private static func spellings(of secret: String) -> [String] {
        let encoded = secret.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "")) ?? secret
        let urlEncoded = secret.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? secret
        return Array(Set([secret, encoded, urlEncoded]))
    }
}

/// Bounded log ring: at most `maxEntries` lines and `maxTotalBytes` bytes, each line capped at
/// `maxLineBytes`, ids that never repeat, secrets redacted on the way in.
struct LogBuffer {
    var maxEntries = 400
    var maxLineBytes = 400
    var maxTotalBytes = 48 * 1024

    private(set) var entries: [LogEntry] = []
    private(set) var totalBytes = 0
    private var nextID = 1

    init() {}

    init(maxEntries: Int, maxLineBytes: Int, maxTotalBytes: Int) {
        self.maxEntries = maxEntries
        self.maxLineBytes = maxLineBytes
        self.maxTotalBytes = maxTotalBytes
    }

    @discardableResult
    mutating func append(_ raw: String) -> LogEntry {
        var text = LogRedactor.redact(raw)
        if text.utf8.count > maxLineBytes {
            var cut = text
            while cut.utf8.count > maxLineBytes - 1 { cut.removeLast() }
            text = cut + "…"
        }
        let entry = LogEntry(id: nextID, text: text)
        nextID += 1
        entries.append(entry)
        totalBytes += text.utf8.count + 1
        var drop = 0
        var bytes = totalBytes
        var count = entries.count
        while (count > maxEntries || bytes > maxTotalBytes) && count > 1 {
            bytes -= entries[drop].text.utf8.count + 1
            count -= 1
            drop += 1
        }
        if drop > 0 {
            entries.removeFirst(drop)
            totalBytes = bytes
        }
        return entry
    }

    var joined: String {
        return entries.map { $0.text }.joined(separator: "\n")
    }
}
