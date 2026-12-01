import Foundation

extension Fmt {
    static func relative(_ date: Date, now: Date = Date()) -> String {
        if now.timeIntervalSince(date) < 60 { return "just now" }
        #if os(Linux)
        let secs = Int(now.timeIntervalSince(date))
        if secs < 3600 { return "\(secs / 60) min. ago" }
        if secs < 86400 { return "\(secs / 3600) hr. ago" }
        return "\(secs / 86400) days ago"
        #else
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "en_US")
        f.unitsStyle = .abbreviated
        return f.localizedString(for: min(date, now), relativeTo: now)
        #endif
    }
}
