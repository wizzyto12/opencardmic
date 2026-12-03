import SwiftUI
import UIKit

/// Shared sheet plumbing: where the content is shown, its measured height for the detent, and the pairing marks.
enum SheetHost { case sheet, pushed }

private struct SheetHostKey: EnvironmentKey { static let defaultValue: SheetHost = .sheet }
private struct SheetHeightSinkKey: EnvironmentKey { static let defaultValue: ((CGFloat) -> Void)? = nil }

extension EnvironmentValues {
    /// Where the shared sheet content is shown: in a bottom sheet or pushed into the Settings navigation stack.
    var sheetHost: SheetHost {
        get { self[SheetHostKey.self] }
        set { self[SheetHostKey.self] = newValue }
    }
    /// Receives the natural height of the sheet content (including its bars and the bottom inset).
    var sheetHeightSink: ((CGFloat) -> Void)? {
        get { self[SheetHeightSinkKey.self] }
        set { self[SheetHeightSinkKey.self] = newValue }
    }
}

struct SheetHeightReporter: ViewModifier {
    var extra: CGFloat
    @Environment(\.sheetHeightSink) private var sink

    func body(content: Content) -> some View {
        content.background(GeometryReader { g in
            let h = (g.size.height + extra).rounded(.up)
            Color.clear
                .onAppear { sink?(h) }
                .onChange(of: h) { sink?($0) }
        })
    }
}

extension View {
    /// Reports this view's height plus `extra` (bars and bottom inset) as the sheet's natural height.
    func reportsSheetHeight(extra: CGFloat) -> some View { modifier(SheetHeightReporter(extra: extra)) }

    @ViewBuilder
    func bounceOnlyWhenNeeded() -> some View {
        if #available(iOS 16.4, *) { scrollBounceBehavior(.basedOnSize) } else { self }
    }
}

/// System sheet presentation: the detent is the measured content height, `.large` stays available, corners and chrome are
/// the system's. A running, non-cancelable phase turns dismissal off.
struct SheetStyle: ViewModifier {
    var dismissable: Bool
    @State private var measured: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .environment(\.sheetHeightSink, { (h: CGFloat) in measured = h })
            .presentationDetents([.height(SheetDetentRule.height(measured: measured, fallback: SheetDetentRule.fallback)), .large])
            .presentationDragIndicator(dismissable ? .visible : .hidden)
            .interactiveDismissDisabled(!dismissable)
    }
}

extension View {
    func sheetStyle(dismissable: Bool = true) -> some View {
        modifier(SheetStyle(dismissable: dismissable))
    }
}

/// The five pairing marks, one persistent view for the whole attempt (never remounted): each device-reported press fills
/// a neutral mark, the authenticated success sweeps them green once and the same marks morph into a check. Drawn from
/// elapsed time since real events, so no delayed callback exists to outlive the screen. Reduce Motion: short fades.
struct PairingMarks: View {
    var presses: Int
    var succeeded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var pressTimes: [Date?] = Array(repeating: nil, count: PairingFlow.requiredPresses)
    @State private var successAt: Date?

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
            Canvas { context, _ in draw(context, now: timeline.date) }
                .frame(width: PairingMarksMath.width, height: PairingMarksMath.height)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(succeeded ? "Device paired" : "Device button presses")
        .accessibilityValue(succeeded ? "" : (PairingFlow.progressValue(presses) ?? "Waiting for device"))
        .onAppear { sync() }
        .onChange(of: presses) { _ in sync() }
        .onChange(of: succeeded) { _ in sync() }
    }

    private func sync() {
        pressTimes = PairingMarksMath.updatedPressTimes(pressTimes, presses: presses, now: Date())
        if succeeded {
            if successAt == nil { successAt = Date() }
        } else {
            successAt = nil
        }
    }

    private func draw(_ context: GraphicsContext, now: Date) {
        let success = successAt.map { now.timeIntervalSince($0) } ?? -1
        let m = PairingMarksMath.morph(elapsed: success, reduceMotion: reduceMotion)
        let ink = PairingMarkColors.ink(dark: scheme == .dark)
        let greenColor = PairingMarkColors.green(dark: scheme == .dark)
        let outlineColor = PairingMarkColors.outline(dark: scheme == .dark)
        for i in 0..<PairingFlow.requiredPresses {
            let pressed = pressTimes[i].map { now.timeIntervalSince($0) } ?? -1
            let fill = PairingMarksMath.fill(elapsed: pressed, reduceMotion: reduceMotion)
            let green = PairingMarksMath.green(index: i, elapsed: success, reduceMotion: reduceMotion)
            let scale = PairingMarksMath.scale(elapsed: pressed, reduceMotion: reduceMotion)
            let seg = PairingMarksMath.segment(index: i, morph: m)
            var ctx = context
            let cx = PairingMarksMath.xs[i], cy = PairingMarksMath.baseline
            ctx.translateBy(x: cx, y: cy)
            ctx.scaleBy(x: scale, y: scale)
            ctx.translateBy(x: -cx, y: -cy)
            let outline = Path(ellipseIn: CGRect(x: cx - 7, y: cy - 7, width: 14, height: 14))
            ctx.stroke(outline, with: .color(outlineColor.opacity(1 - m)), lineWidth: 1.7)
            guard fill > 0 || m > 0 else { continue }
            let alpha = max(fill, m)
            if PairingMarksMath.isDot(morph: m) {
                let r = PairingMarksMath.dotRadius
                let dot = Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r))
                ctx.fill(dot, with: .color(ink.opacity(alpha * (1 - green))))
                ctx.fill(dot, with: .color(greenColor.opacity(alpha * green)))
                continue
            }
            var line = Path()
            line.move(to: CGPoint(x: seg.x1, y: seg.y1))
            line.addLine(to: CGPoint(x: seg.x2, y: seg.y2))
            let style = StrokeStyle(lineWidth: PairingMarksMath.strokeWidth(morph: m), lineCap: .round, lineJoin: .round)
            ctx.stroke(line, with: .color(ink.opacity(alpha * (1 - green))), style: style)
            ctx.stroke(line, with: .color(greenColor.opacity(alpha * green)), style: style)
        }
    }
}

/// The board's mark colours: #dedee4 marks, #73e19b green and #96969f outlines in dark mode; the system equivalents in light.
enum PairingMarkColors {
    static func ink(dark: Bool) -> Color { return dark ? Color(red: 222 / 255, green: 222 / 255, blue: 228 / 255) : Color(uiColor: .darkGray) }
    static func green(dark: Bool) -> Color { return dark ? Color(red: 115 / 255, green: 225 / 255, blue: 155 / 255) : Color(uiColor: .systemGreen) }
    static func outline(dark: Bool) -> Color { return dark ? Color(red: 150 / 255, green: 150 / 255, blue: 159 / 255) : Color(uiColor: .systemGray) }
}
