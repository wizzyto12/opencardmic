import SwiftUI

/// Building blocks of the one setup sheet, sized from the approved board (`sheet-*`, `server-symbol`, `scanner`, `form-field`).
/// Type is `@ScaledMetric` so it follows Dynamic Type; the navigation bar, text fields, disclosure and camera stay native.
enum SetupMetrics {
    static let sidePadding: CGFloat = 20
    static let buttonRadius: CGFloat = 15
    static let fieldRadius: CGFloat = 12
    static let scannerRadius: CGFloat = 20
    static let symbolSize: CGFloat = 64
    static let symbolRadius: CGFloat = 18
    static let artHeight: CGFloat = 120
    static let marksWidth: CGFloat = 240
    static let instructionMaxWidth: CGFloat = 260
    static let actionsMinHeight: CGFloat = 50
}

/// The setup sheet's frame: system navigation bar with Cancel on the left, the title, and Back on the right when the step
/// has one; scrolling content with the actions below it. Reports its natural height for the sheet's detent.
struct SetupFrame<Content: View, Actions: View>: View {
    var title: String
    var cancelVisible = true
    var onCancel: () -> Void
    var backVisible = false
    var onBack: () -> Void = {}
    @ViewBuilder var content: () -> Content
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        content()
                        actions()
                    }
                    .padding(.horizontal, SetupMetrics.sidePadding)
                    .padding(.top, 8)
                    .padding(.bottom, 16)
                    .frame(maxWidth: .infinity)
                    .reportsSheetHeight(extra: proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom)
                }
                .bounceOnlyWhenNeeded()
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(Copy.Setup.cancel, action: onCancel)
                        .opacity(cancelVisible ? 1 : 0)
                        .disabled(!cancelVisible)
                        .accessibilityHidden(!cancelVisible)
                }
                if backVisible {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(Copy.Setup.back, action: onBack)
                    }
                }
            }
        }
    }
}

extension SetupFrame where Actions == EmptyView {
    init(title: String, cancelVisible: Bool = true, onCancel: @escaping () -> Void, backVisible: Bool = false,
         onBack: @escaping () -> Void = {}, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, cancelVisible: cancelVisible, onCancel: onCancel, backVisible: backVisible, onBack: onBack,
                  content: content, actions: { EmptyView() })
    }
}

/// Full-width blue button: 15 pt radius, semibold, 13 pt vertical padding (board `.primary-button`).
struct SetupPrimaryStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundColor(.white)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: SetupMetrics.actionsMinHeight)
            .padding(.horizontal, 16)
            .background(HomeSurface.primary)
            .clipShape(RoundedRectangle(cornerRadius: SetupMetrics.buttonRadius, style: .continuous))
            .opacity(!enabled ? 0.5 : (configuration.isPressed ? 0.85 : 1))
            .contentShape(Rectangle())
    }
}

/// Text button in the tint colour: medium weight, 15 pt radius (board `.secondary-button`).
struct SetupSecondaryStyle: ButtonStyle {
    var fill = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .foregroundColor(.accentColor)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, 14)
            .background(fill ? HomeSurface.button : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: SetupMetrics.buttonRadius, style: .continuous))
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
    }
}

struct SetupPrimaryButton: View {
    var title: String
    var action: () -> Void
    var body: some View {
        Button(action: action) { Text(title) }.buttonStyle(SetupPrimaryStyle())
    }
}

struct SetupSecondaryButton: View {
    var title: String
    var action: () -> Void
    var body: some View {
        Button(action: action) { Text(title) }.buttonStyle(SetupSecondaryStyle())
    }
}

/// 1.5em title, weight 650 → semibold, tight tracking, line height 1.18 (board `.sheet-title`).
struct SetupTitle: View {
    var text: String
    var centered = false
    @ScaledMetric(relativeTo: .title2) private var size: CGFloat = 24

    var body: some View {
        Text(text)
            .font(.system(size: size, weight: .semibold))
            .tracking(-0.8)
            .lineSpacing(0)
            .multilineTextAlignment(centered ? .center : .leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

/// .88em muted caption, line height 1.5, 8 pt below the title (board `.sheet-caption`).
struct SetupCaption: View {
    var text: String
    var centered = false
    @ScaledMetric(relativeTo: .subheadline) private var size: CGFloat = 14

    var body: some View {
        Text(text)
            .font(.system(size: size))
            .foregroundColor(.secondary)
            .lineSpacing(size * 0.5 - 4)
            .multilineTextAlignment(centered ? .center : .leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
            .padding(.top, 8)
    }
}

/// The 64 pt rounded square with the server glyph (board `.server-symbol`), centred.
struct SetupServerSymbol: View {
    @ScaledMetric(relativeTo: .title) private var size: CGFloat = SetupMetrics.symbolSize
    var body: some View {
        Image(systemName: "server.rack")
            .font(.system(size: size * 0.4))
            .foregroundColor(.primary)
            .frame(width: size, height: size)
            .background(Color(uiColor: .systemGray5))
            .clipShape(RoundedRectangle(cornerRadius: SetupMetrics.symbolRadius, style: .continuous))
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
            .accessibilityHidden(true)
    }
}

/// The green check circle of a finished server step (board `.success-icon`: 60 pt, 18 pt above and below).
struct SetupSuccessIcon: View {
    var body: some View {
        Image(systemName: "checkmark.circle")
            .font(.system(size: 60, weight: .regular))
            .foregroundColor(PairingMarkColors.green(dark: true))
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity)
            .accessibilityHidden(true)
    }
}

/// Native field with the board's look: 12 pt radius, 48 pt tall, a 1 pt border (board `.form-field input`).
struct SetupFieldStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 12)
            .frame(minHeight: 48)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .overlay(RoundedRectangle(cornerRadius: SetupMetrics.fieldRadius, style: .continuous)
                        .strokeBorder(Color(uiColor: .separator), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: SetupMetrics.fieldRadius, style: .continuous))
    }
}

extension View {
    func setupField() -> some View { modifier(SetupFieldStyle()) }
}

/// The device stages as one persistent view: the tilted card art, the device name, the title block, the five marks, the
/// status line and one action. Only text and the marks' state change between search, found, connecting, pairing and done,
/// so the marks stay mounted and the check is the same drawing the presses filled.
struct SetupDeviceView: View {
    var model: SetupDeviceModel
    var color: CardColor?
    var serverLine: Bool
    @ScaledMetric(relativeTo: .body) private var nameSize: CGFloat = 16.8
    @ScaledMetric(relativeTo: .footnote) private var statusSize: CGFloat = 13.4
    @ScaledMetric(relativeTo: .footnote) private var lineSize: CGFloat = 12.3
    @ScaledMetric(relativeTo: .body) private var artHeight: CGFloat = SetupMetrics.artHeight

    var body: some View {
        VStack(spacing: 0) {
            if serverLine {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                    Text(Copy.Setup.serverConnectedLine)
                }
                .font(.system(size: lineSize))
                .foregroundColor(PairingMarkColors.green(dark: true))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 4)
                .padding(.bottom, 12)
            }
            CardArt(color: color, height: artHeight, tilted: true)
                .padding(.top, 8)
                .padding(.bottom, 20)
            if let name = model.name {
                Text(name)
                    .font(.system(size: nameSize, weight: .semibold))
                    .tracking(-0.25)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 14)
            }
            SetupTitle(text: model.title, centered: true)
                .frame(maxWidth: SetupMetrics.instructionMaxWidth, minHeight: 58)
            SetupCaption(text: model.caption, centered: true)
                .frame(minHeight: 22)
            PairingMarks(presses: model.presses, succeeded: model.succeeded)
                .frame(maxWidth: SetupMetrics.marksWidth)
                .padding(.top, 10)
                .padding(.bottom, 2)
            Text(model.status)
                .font(.system(size: statusSize))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .frame(minHeight: 22)
                .accessibilityAddTraits(.updatesFrequently)
        }
        .frame(maxWidth: .infinity)
    }
}
