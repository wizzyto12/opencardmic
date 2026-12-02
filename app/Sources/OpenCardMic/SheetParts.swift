import SwiftUI
import UIKit

/// Shared frame of the pairing and firmware sheets: 26 pt side insets, a close control, safe-area bottom spacing.
/// Scrolls instead of clipping at large accessibility sizes.
struct SheetFrame<Content: View, Actions: View>: View {
    var closeLabel: String?
    var onClose: () -> Void
    @ViewBuilder var content: () -> Content
    @ViewBuilder var actions: () -> Actions

    var body: some View {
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
    var height: CGFloat
    var dismissable: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        let styled = content
            .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(height), .large])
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
    /// `height` is the default content height (508 pairing, 560 update); larger Dynamic Type sizes use the full sheet.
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
                    PressDots(filled: PairingFlow.requiredPresses, presses: PairingFlow.requiredPresses)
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
struct PressDots: View {
    var filled: Int
    var presses: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 14) {
            ForEach(0..<PairingFlow.requiredPresses, id: \.self) { i in
                // Each dot pops in with a short spring when the device reports its press. Reduce Motion: plain fade.
                ZStack {
                    Circle()
                        .stroke(i < filled ? Color.blue : Color.secondary, lineWidth: 1.5)
                    Circle()
                        .fill(Color.blue)
                        .scaleEffect(i < filled || reduceMotion ? 1 : 0.2)
                        .opacity(i < filled ? 1 : 0)
                }
                .frame(width: 14, height: 14)
                .animation(reduceMotion ? .easeOut(duration: 0.1) : .spring(response: 0.3, dampingFraction: 0.5),
                           value: i < filled)
                .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Device button presses")
        .accessibilityValue(PairingFlow.progressValue(presses) ?? "Waiting for device")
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
                PressDots(filled: PairingFlow.filledDots(phase), presses: presses)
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

/// The success checkmark: scales in with a spring; Reduce Motion shows it at once.
struct CheckmarkPop: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    var body: some View {
        Image(systemName: "checkmark.circle")
            .font(.system(size: 44))
            .foregroundColor(.green)
            .scaleEffect(shown || reduceMotion ? 1 : 0.3)
            .opacity(shown || reduceMotion ? 1 : 0)
            .accessibilityHidden(true)
            .onAppear {
                if reduceMotion {
                    shown = true
                } else {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.5)) { shown = true }
                }
            }
    }
}
