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
    @ScaledMetric(relativeTo: .body) private var unit: CGFloat = 1

    var body: some View {
        DeviceGlyph(width: (small ? 44 : 56) * unit, height: (small ? 32 : 41) * unit)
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
    var showDots = false

    var body: some View {
        SheetFrame(closeLabel: closeLabel, onClose: onClose, content: {
            VStack(spacing: 12) {
                if let name = deviceName, kind != .success {
                    Text(name).font(.footnote).foregroundColor(.secondary)
                }
                if showDots {
                    PressDots(filled: PairingFlow.requiredPresses, presses: PairingFlow.requiredPresses, confirmed: true)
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

/// Five dots, filled from the device-reported presses. One accessibility element, individual dots hidden.
/// Motion follows the spec: each new press fills blue (0.30 s) with a soft 1.10 swell; once all five are in and have
/// settled, the dots sweep to green left to right; Reduce Motion drops the scale and the stagger.
struct PressDots: View {
    var filled: Int
    var presses: Int?
    /// Five presses are in and the device is being authenticated or already paired: the dots may turn green.
    var confirmed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scales: [CGFloat] = Array(repeating: 1, count: PairingFlow.requiredPresses)
    @State private var seenFilled = 0
    @State private var green = false

    var body: some View {
        HStack(spacing: 14) {
            ForEach(0..<PairingFlow.requiredPresses, id: \.self) { i in
                ZStack {
                    Circle()
                        .stroke(color(i), lineWidth: 1.5)
                    Circle()
                        .fill(color(i))
                        .opacity(i < filled ? 1 : 0)
                }
                .frame(width: 14, height: 14)
                .scaleEffect(scales[i])
                .animation(reduceMotion ? .easeInOut(duration: PairingMotion.reducedFade) : .easeInOut(duration: PairingMotion.fillDuration),
                           value: i < filled)
                .animation(reduceMotion ? .easeInOut(duration: PairingMotion.reducedFade)
                                        : .easeInOut(duration: PairingMotion.sweepDuration)
                                            .delay(PairingMotion.sweepDelay(index: i, reduceMotion: false)),
                           value: green)
                .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Device button presses")
        .accessibilityValue(PairingFlow.progressValue(presses) ?? "Waiting for device")
        .onAppear {
            seenFilled = filled
            if confirmed && filled >= PairingFlow.requiredPresses { green = true }
        }
        .onChange(of: filled) { value in pressed(to: value) }
        .onChange(of: confirmed) { value in settleToGreen(value) }
    }

    private func color(_ i: Int) -> Color {
        if i < filled { return green ? .green : .blue }
        return .secondary
    }

    /// Only dots that are new swell; polling that repeats the same count animates nothing.
    private func pressed(to value: Int) {
        defer { seenFilled = value }
        guard value > seenFilled, !reduceMotion else { return }
        for i in seenFilled..<min(value, PairingFlow.requiredPresses) {
            withAnimation(.spring(response: PairingMotion.popSpringResponse, dampingFraction: PairingMotion.popSpringDamping,
                                  blendDuration: PairingMotion.popSpringBlend)) {
                scales[i] = CGFloat(PairingMotion.popScale)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + PairingMotion.popReleaseDelay) {
                withAnimation(.spring(response: PairingMotion.popSpringResponse, dampingFraction: PairingMotion.popSpringDamping,
                                      blendDuration: PairingMotion.popSpringBlend)) {
                    scales[i] = 1
                }
            }
        }
        if confirmed && value >= PairingFlow.requiredPresses { settleToGreen(true) }
    }

    private func settleToGreen(_ on: Bool) {
        guard on, filled >= PairingFlow.requiredPresses else {
            if !on { green = false }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + PairingMotion.settleAfterFifth) {
            if confirmed { green = true }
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

/// The physical-confirmation step shared by the pairing sheet and the firmware sheet's continuation.
struct PairingProgressStep: View {
    var deviceName: String
    var phase: PairingPhase
    var installed: Bool
    var closeLabel: String? = nil
    var onCancel: () -> Void

    private var presses: Int? {
        if case .waiting(let n) = phase { return n }
        if phase == .authenticating { return PairingFlow.requiredPresses }
        return nil
    }

    var body: some View {
        SheetFrame(closeLabel: closeLabel, onClose: onCancel, content: {
            VStack(spacing: 12) {
                Text(deviceName)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                if installed {
                    SheetTitle(text: Copy.Pairing.installedTitle)
                    SheetCaption(text: Copy.Pairing.installedCaption)
                } else {
                    SheetTitle(text: Copy.Pairing.pressTitle)
                    SheetCaption(text: Copy.Pairing.pressCaption)
                }
                PressDots(filled: PairingFlow.filledDots(phase), presses: presses, confirmed: phase == .authenticating)
                    .padding(.top, 6)
                if phase == .authenticating {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(Copy.Pairing.connecting).font(.subheadline).foregroundColor(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                } else {
                    Text(PairingFlow.pressesText(presses))
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary)
                }
            }
        }, actions: {
            SecondaryActionButton(title: Copy.Pairing.cancel, action: onCancel)
        })
    }
}
