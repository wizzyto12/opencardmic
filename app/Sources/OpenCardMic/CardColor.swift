import Foundation

/// The card's body color, read from the factory device type in its advertisement (second advertised payload, e.g.
/// "ARP301162A39": the ASCII digit at offset 8 is 1 orange, 2 black, 3 silver; anything else is unknown).
enum CardColor: String, Codable, CaseIterable, Equatable {
    case black, silver, orange

    var title: String {
        switch self {
        case .black: return "Black"
        case .silver: return "Silver"
        case .orange: return "Orange"
        }
    }
}

enum CardColorParser {
    /// The iOS manufacturer-data blob is ASCII end to end: client id, 16-character serial, a separator, then the device type
    /// token ("A" + "RP301..."). Anything that is not clean ASCII, or has no such token, is unknown (nil).
    static func parse(_ blob: [UInt8]) -> CardColor? {
        guard blob.count >= 24 + 10, !blob.contains(where: { $0 >= 0x80 }) else { return nil }
        let chars = blob.map { Character(UnicodeScalar($0)) }
        // The device type starts at "ARP3" after the serial (characters 8..<24).
        var i = 24
        while i + 4 <= chars.count {
            if chars[i] == "A", chars[i + 1] == "R", chars[i + 2] == "P", chars[i + 3] == "3" { break }
            i += 1
        }
        guard i + 9 <= chars.count, chars[i] == "A", chars[i + 1] == "R", chars[i + 2] == "P" else { return nil }
        switch chars[i + 8] {
        case "1": return .orange
        case "2": return .black
        case "3": return .silver
        default: return nil
        }
    }
}

/// Detected and manually chosen colors per serial. The choice wins; "Automatic" is no choice.
struct CardColorStore: Codable, Equatable {
    var detected: [String: CardColor] = [:]
    var chosen: [String: CardColor] = [:]

    func effective(_ serial: String?) -> CardColor? {
        guard let serial = serial else { return nil }
        return chosen[serial] ?? detected[serial]
    }

    /// Returns true when something changed (and so needs saving).
    @discardableResult
    mutating func detect(serial: String, color: CardColor) -> Bool {
        guard detected[serial] != color else { return false }
        detected[serial] = color
        return true
    }

    mutating func choose(serial: String, color: CardColor?) {
        if let color = color { chosen[serial] = color } else { chosen.removeValue(forKey: serial) }
    }

    mutating func forget(serial: String) {
        detected.removeValue(forKey: serial)
        chosen.removeValue(forKey: serial)
    }
}

enum CardColorLabel {
    /// The "Automatic" choice in Device Info says what was detected, or that nothing was yet (a connected device does not
    /// advertise, so the color is read the next time a scan sees it).
    static func automatic(detected: CardColor?) -> String {
        guard let detected = detected else { return "Automatic (not detected yet)" }
        return "Automatic (\(detected.title))"
    }
}
