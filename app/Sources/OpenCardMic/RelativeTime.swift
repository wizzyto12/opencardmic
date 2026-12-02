import Foundation

extension Fmt {
    /// "just now", "5 min ago", "2 h ago", "3 days ago". The same wording on every platform (the system formatter
    /// abbreviates to "5m ago" / "3d ago").
    static func relative(_ date: Date, now: Date = Date()) -> String {
        let secs = Int(now.timeIntervalSince(date))
        if secs < 60 { return "just now" }
        if secs < 3600 { return "\(secs / 60) min ago" }
        if secs < 86400 { return "\(secs / 3600) h ago" }
        let days = secs / 86400
        return days == 1 ? "1 day ago" : "\(days) days ago"
    }

    /// Kept for text that comes from elsewhere: "5 min. ago" -> "5 min ago", "2 hr. ago" -> "2 h ago".
    static func plain(_ text: String) -> String {
        return text.replacingOccurrences(of: "min.", with: "min")
            .replacingOccurrences(of: "hr.", with: "h")
            .replacingOccurrences(of: "sec.", with: "s")
    }
}
