import Foundation

/// Exact timings of the pairing motion (spec: "Calm pairing motion"). Pure numbers so they can be tested and the views
/// only apply them.
enum PairingMotion {
    /// A new press: the dot fills blue (ease-in-out) and swells softly, then settles back.
    static let fillDuration = 0.30
    static let popScale = 1.10
    static let popSpringResponse = 0.65
    static let popSpringDamping = 0.90
    static let popSpringBlend = 0.12
    static let popReleaseDelay = 0.24
    /// After the fifth press settles, the dots sweep to green left to right.
    static let settleAfterFifth = 0.70
    static let sweepDuration = 0.45
    static let sweepStagger = 0.08
    /// All-green hold, then the checkmark.
    static let holdBeforeCheckmark = 0.30
    static let checkmarkDuration = 0.36
    static let checkmarkStartScale = 0.96
    static let detentDuration = 0.35
    /// Reduce Motion: no scale, no stagger, no height interpolation; short fades.
    static let reducedFade = 0.20

    static func sweepDelay(index: Int, reduceMotion: Bool) -> Double {
        return reduceMotion ? 0 : Double(index) * sweepStagger
    }

    /// When the last dot has turned green, measured from the start of the sweep.
    static func sweepEnd(dots: Int, reduceMotion: Bool) -> Double {
        return reduceMotion ? reducedFade : sweepDuration + Double(max(0, dots - 1)) * sweepStagger
    }

    /// Seconds after the fifth press: when the green sweep starts and when the checkmark may appear (never before
    /// real success; this only says how long the success mark waits once success is known and the dots are settled).
    static func timeline(dots: Int = 5, reduceMotion: Bool) -> (greenStart: Double, checkmarkStart: Double) {
        let green = settleAfterFifth
        let check = green + sweepEnd(dots: dots, reduceMotion: reduceMotion) + (reduceMotion ? 0.20 : holdBeforeCheckmark)
        return (green, check)
    }
}

enum SheetDetentRule {
    /// Used until the content has been measured.
    static let fallback: CGFloat = 360

    /// The detent height: the measured natural height once known, the fallback before that. Never below the fallback
    /// minus nothing: a zero or tiny measurement (not laid out yet) is ignored.
    static func height(measured: CGFloat, fallback: CGFloat) -> CGFloat {
        return measured >= 100 ? measured : fallback
    }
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
