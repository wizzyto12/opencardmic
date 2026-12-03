import Foundation

enum SheetDetentRule {
    /// Used until the content has been measured.
    static let fallback: CGFloat = 360

    /// The detent height: the measured natural height once known, the fallback before that. Never below the fallback
    /// minus nothing: a zero or tiny measurement (not laid out yet) is ignored.
    static func height(measured: CGFloat, fallback: CGFloat) -> CGFloat {
        return measured >= 100 ? measured : fallback
    }

    /// The board's shell: every update phase sits on at least this surface (plus the native bottom inset, added once).
    static let updateMinimum: CGFloat = 490

    /// A stable detent: never below `minimum + bottomInset`, grows only for content that really needs more, and never
    /// shrinks back between phases of one flow (`previous` is the last height the flow used).
    static func stable(measured: CGFloat, previous: CGFloat, minimum: CGFloat, bottomInset: CGFloat) -> CGFloat {
        let floor = minimum + bottomInset
        let content = measured >= 100 ? measured : 0
        return max(floor, content, previous)
    }
}

/// Decorative card art sizes: the hero art is 120 pt, 90 pt at the accessibility Dynamic Type sizes, never scaled with text.
enum ArtMetrics {
    static let hero: CGFloat = 120
    static let heroAccessibility: CGFloat = 90
    static func heroHeight(accessibility: Bool) -> CGFloat { return accessibility ? heroAccessibility : hero }
}

/// Geometry and timing of the five pairing marks. Everything is a pure function of elapsed time since a real event (a
/// device-reported press, the authenticated success), so nothing is scheduled and nothing can fire after the view is gone.
/// Neutral marks fill from device presses; green and the check come only from authenticated success.
enum PairingMarksMath {
    static let width = 240.0
    static let height = 104.0
    static let baseline = 52.0
    static let xs: [Double] = [46, 83, 120, 157, 194]
    /// The check polyline the five segments morph into (6 points, 5 segments).
    static let check: [(x: Double, y: Double)] = [(96, 50), (104, 58), (112, 66), (123, 54), (134, 42), (145, 30)]

    static let fillSeconds = 0.30
    static let popSeconds = 0.70
    static let popScale = 0.10
    static let sweepStagger = 0.055
    static let sweepSeconds = 0.24
    static let morphStart = 0.48
    static let morphSeconds = 0.57
    static let reducedSeconds = 0.20
    /// Reduce Motion: the green and the check arrive at once (board: 90 ms), the whole result is over in 180 ms.
    static let reducedSweep = 0.09
    static let reducedTotal = 0.18

    static func clamp(_ v: Double) -> Double { return min(1, max(0, v)) }
    /// The board's ease-out cubic.
    static func ease(_ t: Double) -> Double { return 1 - pow(1 - t, 3) }

    /// How much a mark is filled, `elapsed` seconds after its press (negative: not pressed yet).
    static func fill(elapsed: Double, reduceMotion: Bool) -> Double {
        guard elapsed >= 0 else { return 0 }
        return clamp(elapsed / (reduceMotion ? reducedSeconds : fillSeconds))
    }

    /// A soft swell after a press; none with Reduce Motion.
    static func scale(elapsed: Double, reduceMotion: Bool) -> Double {
        guard !reduceMotion, elapsed >= 0, elapsed < popSeconds else { return 1 }
        return 1 + popScale * sin(Double.pi * elapsed / popSeconds)
    }

    /// 0 neutral ... 1 green, for mark `index`, `elapsed` seconds after authenticated success.
    static func green(index: Int, elapsed: Double, reduceMotion: Bool) -> Double {
        guard elapsed >= 0 else { return 0 }
        if reduceMotion { return clamp(elapsed / reducedSweep) }
        return clamp((elapsed - Double(index) * sweepStagger) / sweepSeconds)
    }

    /// 0 dots ... 1 check.
    static func morph(elapsed: Double, reduceMotion: Bool) -> Double {
        guard elapsed >= 0 else { return 0 }
        if reduceMotion { return elapsed >= reducedSweep ? 1 : 0 }
        return ease(clamp((elapsed - morphStart) / morphSeconds))
    }

    static func strokeWidth(morph m: Double) -> Double { return 14 - 9 * m }

    /// A dot is drawn as a filled ellipse; a zero-length stroke with round caps is not reliably drawn by Core Graphics.
    static let dotRadius = 7.0
    static func isDot(morph m: Double) -> Bool { return m <= 0.001 }

    /// Segment of mark `index` at morph `m`: a dot (zero length) turning into one stroke of the check.
    static func segment(index: Int, morph m: Double) -> (x1: Double, y1: Double, x2: Double, y2: Double) {
        let x = xs[index]
        let a = check[index], b = check[index + 1]
        return (x + (a.x - x) * m, baseline + (a.y - baseline) * m, x + (b.x - x) * m, baseline + (b.y - baseline) * m)
    }

    /// Seconds until the check has fully formed after success.
    static func total(reduceMotion: Bool) -> Double {
        return reduceMotion ? reducedTotal : morphStart + morphSeconds
    }

    /// Seconds since the success, or -1 (no check, no green) whenever the current phase is not a success: the marks are
    /// derived from the phase every frame, so a latched time can never draw a check next to failure copy.
    static func successElapsed(succeeded: Bool, since: Date?, now: Date) -> Double {
        guard succeeded, let since = since else { return -1 }
        return now.timeIntervalSince(since)
    }

    /// Seconds since mark `index` was pressed, or -1 when the current count does not include it.
    static func pressElapsed(index: Int, presses: Int, since: Date?, now: Date) -> Double {
        guard index < min(max(presses, 0), xs.count), let since = since else { return -1 }
        return now.timeIntervalSince(since)
    }

    /// New press times for a reported count: only marks that are new get a time; a repeated or lower count keeps what is
    /// there (a lower count after a device-side restart of the attempt clears the later marks).
    static func updatedPressTimes(_ times: [Date?], presses: Int, now: Date) -> [Date?] {
        var out = times
        let n = min(max(presses, 0), xs.count)
        for i in 0..<xs.count {
            if i < n { if out[i] == nil { out[i] = now } } else { out[i] = nil }
        }
        return out
    }
}
