import SwiftUI
import UIKit

/// Shared frame of the pairing and firmware sheets: 26 pt side insets, a close control, safe-area bottom spacing.
/// Scrolls instead of clipping at large accessibility sizes.
/// The content height of a sheet including the bottom safe-area inset, published by `SheetFrame` and read by `SheetStyle`.
struct SheetContentHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

extension View {
    /// Reports this view's height plus the bottom safe-area inset as the sheet's natural height.
    func reportsSheetHeight(bottomInset: CGFloat) -> some View {
        background(GeometryReader { g in
            Color.clear.preference(key: SheetContentHeight.self, value: (g.size.height + bottomInset).rounded(.up))
        })
    }
}

struct SheetFrame<Content: View, Actions: View>: View {
    var closeLabel: String?
    var onClose: () -> Void
    @ViewBuilder var content: () -> Content
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        GeometryReader { proxy in
            frame(bottomInset: proxy.safeAreaInsets.bottom)
        }
    }

    private func frame(bottomInset: CGFloat) -> some View {
        ZStack(alignment: .topTrailing) {
            ScrollView {
                VStack(spacing: 14) {
                    content()
                        .frame(maxWidth: .infinity)
                    actions()
                        .padding(.top, 10)
                }
                .padding(.horizontal, 26)
                .padding(.top, 52)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity)
                .reportsSheetHeight(bottomInset: bottomInset)
            }
            if let label = closeLabel {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.bold))
                        .foregroundColor(.secondary)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Color(uiColor: .tertiarySystemFill)))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 10)
                .padding(.trailing, 14)
                .accessibilityLabel(label)
            }
        }
    }
}

extension SheetFrame where Actions == EmptyView {
    init(closeLabel: String?, onClose: @escaping () -> Void, @ViewBuilder content: @escaping () -> Content) {
        self.init(closeLabel: closeLabel, onClose: onClose, content: content, actions: { EmptyView() })
    }
}

struct SheetStyle: ViewModifier {
    /// Fallback until the content has been measured.
    var height: CGFloat
    var dismissable: Bool
    @State private var measured: CGFloat = 0

    func body(content: Content) -> some View {
        // The detent is the measured content height (plus the bottom inset), so nothing is cut off at any text size; the
        // sheet's own scroll view covers content taller than the screen, and `.large` stays available.
        let styled = content
            .onPreferenceChange(SheetContentHeight.self) { measured = $0 }
            .presentationDetents([.height(SheetDetentRule.height(measured: measured, fallback: height)), .large])
            .presentationDragIndicator(dismissable ? .visible : .hidden)
            .interactiveDismissDisabled(!dismissable)
        if #available(iOS 16.4, *) {
            styled.presentationCornerRadius(32)
        } else {
            styled
        }
    }
}

extension View {
    /// `height` comes from `SheetHeights` (reference 390 x 844 screen); the detent change animates 0.35 s ease-in-out.
    func sheetStyle(height: CGFloat, dismissable: Bool = true) -> some View {
        modifier(SheetStyle(height: height, dismissable: dismissable))
    }
}

/// The device illustration used by both sheets: the app's rectangle + waveform glyph, larger.
struct SheetDeviceArt: View {
    var small = false

    var body: some View {
        DeviceGlyph(width: small ? 84 : 118, height: small ? 62 : 87)
            .padding(.vertical, small ? 6 : 12)
    }
}

struct PrimaryActionButton: View {
    var title: String
    var action: () -> Void
    var body: some View {
        Button(title, action: action)
            .buttonStyle(TileProminentStyle())
            .frame(minHeight: 50)
    }
}

struct SecondaryActionButton: View {
    var title: String
    var action: () -> Void
    var body: some View {
        Button(title, action: action)
            .buttonStyle(TileSecondaryStyle())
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
                        .font(.system(size: 44))
                        .foregroundColor(.secondary)
                        .accessibilityHidden(true)
                case .neutral:
                    EmptyView()
                }
                SheetDeviceArt(small: true)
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
            .font(.system(size: 44))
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
                SheetDeviceArt(small: true)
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
