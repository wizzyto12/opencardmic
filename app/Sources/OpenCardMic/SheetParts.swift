import SwiftUI
import UIKit

/// Shared frame of the pairing and firmware sheets: 26 pt side insets, a close control, safe-area bottom spacing.
/// Scrolls instead of clipping at large accessibility sizes.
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

/// Shared frame of the pairing and firmware sheets: a system navigation bar with a Cancel/Close item, scrolling content and
/// the actions below it. Pushed into Settings it is plain scrolling content under the navigation bar the stack already has.
struct SheetFrame<Content: View, Actions: View>: View {
    var closeLabel: String?
    var onClose: () -> Void
    @ViewBuilder var content: () -> Content
    @ViewBuilder var actions: () -> Actions
    @Environment(\.sheetHost) private var host

    var body: some View {
        if host == .pushed {
            scroll(extra: 0)
                .background(Color(uiColor: .systemGroupedBackground))
        } else {
            NavigationStack {
                GeometryReader { proxy in
                    scroll(extra: proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom)
                }
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if let label = closeLabel {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(label == Copy.Pairing.close ? Copy.Pairing.cancel : "Close", action: onClose)
                                .accessibilityLabel(label)
                        }
                    }
                }
                .toolbar(closeLabel == nil ? .hidden : .automatic, for: .navigationBar)
            }
        }
    }

    private func scroll(extra: CGFloat) -> some View {
        ScrollView {
            VStack(spacing: 16) {
                content()
                    .frame(maxWidth: .infinity)
                actions()
            }
            .padding(.horizontal, 20)
            .padding(.top, host == .sheet && closeLabel == nil ? 28 : 8)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity)
            .reportsSheetHeight(extra: extra)
        }
        .bounceOnlyWhenNeeded()
    }
}

extension SheetFrame where Actions == EmptyView {
    init(closeLabel: String?, onClose: @escaping () -> Void, @ViewBuilder content: @escaping () -> Content) {
        self.init(closeLabel: closeLabel, onClose: onClose, content: content, actions: { EmptyView() })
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

/// A compact device identifier for sheet content.
struct SheetDeviceArt: View {
    var small = false
    var color: CardColor? = nil
    @ScaledMetric(relativeTo: .body) private var unit: CGFloat = 1

    var body: some View {
        CardArt(color: color, height: (small ? 64 : 88) * unit)
            .accessibilityHidden(true)
    }
}

struct PrimaryActionButton: View {
    var title: String
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }
}

struct SecondaryActionButton: View {
    var title: String
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
    }
}

/// One result screen for success and failure in both sheets: symbol, small device art, title, caption, one primary action.
struct ResultStep: View {
    enum Kind { case success, failure, neutral }
    var kind: Kind
    var deviceName: String?
    var title: String
    var caption: String?
    var closeLabel: String?
    var onClose: () -> Void = {}
    var primaryTitle: String?
    var primary: () -> Void = {}

    var body: some View {
        SheetFrame(closeLabel: closeLabel, onClose: onClose, content: {
            VStack(spacing: 12) {
                if let name = deviceName, kind != .success {
                    Text(name).font(.footnote).foregroundColor(.secondary)
                }
                switch kind {
                case .success:
                    CheckmarkPop()
                case .failure:
                    Image(systemName: "exclamationmark.circle")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                        .accessibilityHidden(true)
                case .neutral:
                    EmptyView()
                }
                SheetTitle(text: title)
                if let caption = caption { SheetCaption(text: caption) }
            }
        }, actions: {
            if let t = primaryTitle { PrimaryActionButton(title: t, action: primary) }
        })
    }
}

struct SheetTitle: View {
    var text: String
    var body: some View {
        Text(text)
            .font(.title2.weight(.semibold))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }
}

struct SheetCaption: View {
    var text: String
    var body: some View {
        Text(text)
            .font(.subheadline)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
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
            var line = Path()
            line.move(to: CGPoint(x: seg.x1, y: seg.y1))
            line.addLine(to: CGPoint(x: seg.x2, y: seg.y2))
            let style = StrokeStyle(lineWidth: PairingMarksMath.strokeWidth(morph: m), lineCap: .round, lineJoin: .round)
            let alpha = max(fill, m)
            ctx.stroke(line, with: .color(ink.opacity(alpha * (1 - green))), style: style)
            ctx.stroke(line, with: .color(greenColor.opacity(alpha * green)), style: style)
        }
    }
}

/// The success mark: opacity 0 to 1 and scale 0.96 to 1, ease-in-out 0.36 s, after the all-green hold. Reduce Motion:
/// a 0.20 s opacity fade only. It is only ever created after real success.
struct CheckmarkPop: View {
    var delay: Double = PairingMotion.timeline(reduceMotion: false).checkmarkStart - PairingMotion.settleAfterFifth
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    var body: some View {
        Image(systemName: "checkmark.circle")
            .font(.system(.largeTitle))
            .imageScale(.large)
            .foregroundColor(.green)
            .opacity(shown ? 1 : 0)
            .scaleEffect(shown || reduceMotion ? 1 : CGFloat(PairingMotion.checkmarkStartScale))
            .accessibilityHidden(true)
            .onAppear {
                let wait = reduceMotion ? 0 : delay
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                    withAnimation(reduceMotion ? .easeInOut(duration: PairingMotion.reducedFade)
                                               : .easeInOut(duration: PairingMotion.checkmarkDuration)) { shown = true }
                }
            }
    }
}

/// The whole pairing attempt as one surface: intro, five presses, authentication and success are states of this view, so
/// the marks stay mounted from the first press to the check. Shared by the pairing sheet and the update continuation.
struct PairingStage: View {
    var deviceName: String
    var phase: PairingPhase
    var installed: Bool
    var color: CardColor? = nil
    var closeLabel: String? = nil
    var onCancel: () -> Void
    var onDone: () -> Void = {}

    private var presses: Int {
        switch phase {
        case .waiting(let n): return n ?? 0
        case .authenticating, .success: return PairingFlow.requiredPresses
        default: return 0
        }
    }

    private var succeeded: Bool { return phase == .success }

    var body: some View {
        SheetFrame(closeLabel: succeeded ? nil : closeLabel, onClose: onCancel, content: {
            VStack(spacing: 12) {
                SheetDeviceArt(small: true, color: color)
                Text(deviceName)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                if succeeded {
                    SheetTitle(text: Copy.Pairing.successTitle)
                    SheetCaption(text: Copy.Pairing.successCaption(deviceName))
                } else if installed {
                    SheetTitle(text: Copy.Pairing.installedTitle)
                    SheetCaption(text: Copy.Pairing.installedCaption)
                } else {
                    SheetTitle(text: Copy.Pairing.pressTitle)
                    SheetCaption(text: Copy.Pairing.pressCaption)
                }
                PairingMarks(presses: presses, succeeded: succeeded)
                    .padding(.top, 6)
                if phase == .authenticating {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(Copy.Pairing.connecting).font(.subheadline).foregroundColor(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                } else if !succeeded {
                    Text(PairingFlow.pressesText(phase == .intro ? nil : presses))
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary)
                }
            }
        }, actions: {
            if succeeded {
                PrimaryActionButton(title: Copy.Pairing.done, action: onDone)
            } else if closeLabel == nil {
                // One visible Cancel: the navigation bar has it whenever there is a close label.
                SecondaryActionButton(title: Copy.Pairing.cancel, action: onCancel)
            }
        })
    }
}

/// The board's mark colours: #dedee4 marks, #73e19b green and #96969f outlines in dark mode; the system equivalents in light.
enum PairingMarkColors {
    static func ink(dark: Bool) -> Color { return dark ? Color(red: 222 / 255, green: 222 / 255, blue: 228 / 255) : Color(uiColor: .darkGray) }
    static func green(dark: Bool) -> Color { return dark ? Color(red: 115 / 255, green: 225 / 255, blue: 155 / 255) : Color(uiColor: .systemGreen) }
    static func outline(dark: Bool) -> Color { return dark ? Color(red: 150 / 255, green: 150 / 255, blue: 159 / 255) : Color(uiColor: .systemGray) }
}
