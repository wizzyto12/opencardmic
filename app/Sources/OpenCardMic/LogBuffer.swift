import Foundation

struct LogEntry: Identifiable, Equatable {
    let id: Int
    let text: String
}

enum LogRedactor {
    private static let patterns: [(NSRegularExpression, String)] = {
        let specs: [(String, String)] = [
            ("(?i)(bearer\\s+)[A-Za-z0-9._~+/=-]+", "$1[redacted]"),
            ("(?i)\\b(token|key|secret|password|authorization)(\\s*[=:]\\s*)[^\\s&\"']+", "$1$2[redacted]"),
            ("(?i)(://)[^/\\s:@]+:[^/\\s@]*@", "$1[redacted]@")
        ]
        return specs.compactMap { spec in
            (try? NSRegularExpression(pattern: spec.0)).map { ($0, spec.1) }
        }
    }()

    static func redact(_ text: String) -> String {
        var out = text
        for (re, template) in patterns {
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = re.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: template)
        }
        return out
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
