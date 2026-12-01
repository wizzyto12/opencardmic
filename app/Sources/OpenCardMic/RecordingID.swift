import Foundation

/// A recording is identified by the device it came from and its file name; the name alone is not unique.
struct RecordingID: Hashable, Codable, Comparable, CustomStringConvertible {
    let cardSerial: String
    let name: String

    var key: String { return cardSerial + "/" + name }
    var description: String { return key }

    static func < (a: RecordingID, b: RecordingID) -> Bool {
        if a.name != b.name { return a.name < b.name }
        return a.cardSerial < b.cardSerial
    }
}

enum RecordingFilename {
    /// `YYYYMMDD_HHMMSS.asr`, ASCII digits only.
    static func isValid(_ name: String) -> Bool {
        let b = Array(name.utf8)
        guard b.count == 19 else { return false }
        for (i, c) in b.enumerated() {
            switch i {
            case 8:
                if c != 0x5F { return false }
            case 15:
                if c != 0x2E { return false }
            case 16:
                if c != 0x61 { return false }
            case 17:
                if c != 0x73 { return false }
            case 18:
                if c != 0x72 { return false }
            default:
                if c < 0x30 || c > 0x39 { return false }
            }
        }
        return true
    }
}

enum SizeBounds {
    /// Same ceiling as the receiver (500 MiB).
    static let maxRecordingBytes = 500 * 1024 * 1024

    static func isValid(_ size: Int) -> Bool {
        return size > 0 && size <= maxRecordingBytes
    }
}

enum PathSafety {
    static func isContained(_ url: URL, in dir: URL) -> Bool {
        let d = dir.standardizedFileURL.path
        let p = url.standardizedFileURL.path
        let prefix = d.hasSuffix("/") ? d : d + "/"
        return p.hasPrefix(prefix) && p.count > prefix.count
    }

    /// `<base>/<serial>/<name>` for a valid serial and file name that stays inside `base`; otherwise nil.
    static func pendingFile(base: URL, serial: String, name: String) -> URL? {
        guard RecordingFilename.isValid(name),
              CardMatcher.normalizeSerial(serial) == serial else { return nil }
        let url = base.appendingPathComponent(serial, isDirectory: true).appendingPathComponent(name)
        return isContained(url, in: base) ? url : nil
    }
}
