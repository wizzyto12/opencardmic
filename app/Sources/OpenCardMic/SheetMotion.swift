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

/// Visible heights of the compact sheets, in points, as `.height(...)` values for a 390 x 844 reference screen (the
/// spec's whole-sheet height minus the 34 pt bottom inset). Larger text and accessibility sizes use the full sheet.
enum SheetHeights {
    static let bottomInsetReference: CGFloat = 34

    /// Fallback until a sheet is measured: the detent includes the bottom inset, so the spec's whole-sheet height is used as is.
    private static func ref(_ visible: CGFloat) -> CGFloat { return visible }

    enum Pairing {
        case introOrSuccess, presses, timeoutOrRefused
    }

    enum Update {
        case available, blocked, downloading, installing, restartingOrUpdated, pairing, failed
    }

    static func height(_ s: Pairing) -> CGFloat {
        switch s {
        case .introOrSuccess: return ref(400)
        case .presses: return ref(460)
        case .timeoutOrRefused: return ref(420)
        }
    }

    static func height(_ s: Update) -> CGFloat {
        switch s {
        case .available: return ref(420)
        case .blocked: return ref(440)
        case .downloading: return ref(400)
        case .installing: return ref(460)
        case .restartingOrUpdated: return ref(340)
        case .pairing: return ref(460)
        case .failed: return ref(400)
        }
    }

    static func pairing(for phase: PairingPhase) -> Pairing {
        switch phase {
        case .intro, .success: return .introOrSuccess
        case .waiting, .authenticating: return .presses
        case .timedOut, .refused: return .timeoutOrRefused
        }
    }
}

enum SheetDetentRule {
    /// The detent height: the measured natural height once known, the fallback before that. Never below the fallback
    /// minus nothing: a zero or tiny measurement (not laid out yet) is ignored.
    static func height(measured: CGFloat, fallback: CGFloat) -> CGFloat {
        return measured >= 100 ? measured : fallback
    }
}
