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

/// The native bottom safe-area inset of the key window (home indicator), added to a sheet's detent exactly once.
enum SheetInsets {
    static var bottom: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow } ?? scenes.first?.windows.first
        let inset = window?.safeAreaInsets.bottom ?? 0
        return inset > 0 ? min(inset, 40) : 34
    }
    /// The inline navigation bar of a sheet. Measured insets above this are layout noise, not chrome.
    static let navigationBar: CGFloat = 56
}

/// Reports the content's natural height (laid out unconstrained, so a taller proposal never inflates it) plus the
/// bar, and the bottom inset. Only the content is measured, never the space the sheet was given.
struct SheetHeightReporter: ViewModifier {
    var extra: CGFloat
    @Environment(\.sheetHeightSink) private var sink

    func body(content: Content) -> some View {
        content
            .fixedSize(horizontal: false, vertical: true)
            .background(GeometryReader { g in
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

/// System sheet presentation for the update flow: one stable surface, at least the board's 490 pt plus the bottom inset,
/// that grows only for content that really needs more (and at accessibility sizes `.large` is available) and does not
/// shrink between phases. Corners and chrome are the system's. A running, non-cancelable phase turns dismissal off.
struct SheetStyle: ViewModifier {
    var dismissable: Bool
    @State private var measured: CGFloat = 0
    @State private var used: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var typeSize

    private var height: CGFloat {
        return SheetDetentRule.stable(measured: measured, previous: used, minimum: SheetDetentRule.updateMinimum,
                                      bottomInset: SheetInsets.bottom)
    }

    func body(content: Content) -> some View {
        content
            .environment(\.sheetHeightSink, { (h: CGFloat) in
                measured = h
                used = max(used, h)
            })
            .presentationDetents(typeSize.isAccessibilitySize ? [.height(height), .large] : [.height(height)])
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
        let success = PairingMarksMath.successElapsed(succeeded: succeeded, since: successAt, now: now)
        let m = PairingMarksMath.morph(elapsed: success, reduceMotion: reduceMotion)
        let ink = PairingMarkColors.ink(dark: scheme == .dark)
        let greenColor = PairingMarkColors.green(dark: scheme == .dark)
        let outlineColor = PairingMarkColors.outline(dark: scheme == .dark)
        for i in 0..<PairingFlow.requiredPresses {
            let pressed = PairingMarksMath.pressElapsed(index: i, presses: presses, since: pressTimes[i], now: now)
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

/// The sheets' shared primary action: full width inside the 20 pt body inset, 48 pt tall (at least), 15 pt radius, 16 pt
/// semibold, filled `#0862C9`. At accessibility sizes the label gets 13 pt of vertical padding and the button grows.
struct SheetPrimaryStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 16

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: size, weight: .semibold))
            .foregroundColor(.white)
            .multilineTextAlignment(.center)
            .padding(.vertical, typeSize.isAccessibilitySize ? 13 : 0)
            .frame(maxWidth: .infinity, minHeight: SheetMetrics.actionMinHeight)
            .padding(.horizontal, 16)
            .background(HomeSurface.primary)
            .clipShape(RoundedRectangle(cornerRadius: SheetMetrics.buttonRadius, style: .continuous))
            .opacity(!enabled ? 0.5 : (configuration.isPressed ? 0.85 : 1))
            .contentShape(Rectangle())
    }
}

/// The quiet sheet action: pale-blue text, optional gray fill, same radius and type.
struct SheetSecondaryStyle: ButtonStyle {
    var fill = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 16

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: size, weight: .medium))
            .foregroundColor(fill ? .primary : BoardColor.link)
            .multilineTextAlignment(.center)
            .padding(.vertical, typeSize.isAccessibilitySize ? 13 : 0)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, 14)
            .background(fill ? HomeSurface.button : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: SheetMetrics.buttonRadius, style: .continuous))
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
    }
}

enum SheetMetrics {
    static let sideInset: CGFloat = 20
    static let buttonRadius: CGFloat = 15
    static let actionMinHeight: CGFloat = 48
}
