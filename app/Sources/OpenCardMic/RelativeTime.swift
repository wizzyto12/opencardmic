import Foundation

extension Fmt {
    static func relative(_ date: Date, now: Date = Date()) -> String {
        if now.timeIntervalSince(date) < 60 { return "just now" }
        #if os(Linux)
        let secs = Int(now.timeIntervalSince(date))
        if secs < 3600 { return "\(secs / 60) min ago" }
        if secs < 86400 { return "\(secs / 3600) h ago" }
        return "\(secs / 86400) days ago"
        #else
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "en_US")
        f.unitsStyle = .abbreviated
        return plain(f.localizedString(for: min(date, now), relativeTo: now))
        #endif
    }

    /// "5 min. ago" -> "5 min ago", "2 hr. ago" -> "2 h ago" (the system's abbreviations carry stray full stops).
    static func plain(_ text: String) -> String {
        return text.replacingOccurrences(of: "min.", with: "min")
            .replacingOccurrences(of: "hr.", with: "h")
            .replacingOccurrences(of: "sec.", with: "s")
    }
}
