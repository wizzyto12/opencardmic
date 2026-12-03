import SwiftUI

/// Pieces of the Device Update surface, sized from the approved board (390 pt wide phone, CSS px = pt).
enum UpdateStyle {
    /// Horizontal padding of the sheet body (20 at the phone width the board is drawn for).
    static let sideInset: CGFloat = SheetMetrics.sideInset
    /// Callout surface (#303035 on the sheet).
    static let calloutRadius: CGFloat = 14
    /// The green check of the done state (.success-icon 60).
    static let checkSize: CGFloat = 60
}

/// Text at a board size that still follows Dynamic Type.
private struct BoardFont: ViewModifier {
    @ScaledMetric private var size: CGFloat
    var weight: Font.Weight

    init(size: CGFloat, weight: Font.Weight, relativeTo style: Font.TextStyle) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: style)
        self.weight = weight
    }

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: weight))
    }
}

extension View {
    func boardFont(_ size: CGFloat, _ weight: Font.Weight = .regular, relativeTo style: Font.TextStyle = .body) -> some View {
        modifier(BoardFont(size: size, weight: weight, relativeTo: style))
    }
}

/// The sheet's frame: the system navigation bar with "Device Update" and an optional leading button, one scroll owner,
/// content left-aligned on a 20 pt inset. Pushed into Settings it is the scroll content under that stack's bar.
struct UpdateFrame<Content: View, Actions: View>: View {
    var leading: String?
    var onLeading: () -> Void
    @ViewBuilder var content: () -> Content
    @ViewBuilder var actions: () -> Actions
    @Environment(\.sheetHost) private var host

    var body: some View {
        if host == .pushed {
            scroll(extra: 0)
                .background(Color(uiColor: .systemGroupedBackground))
        } else {
            NavigationStack {
                scroll(extra: SheetInsets.navigationBar + SheetInsets.bottom)
                .navigationTitle(Copy.Update.screenTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if let label = leading {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(label, action: onLeading)
                        }
                    }
                }
            }
        }
    }

    private func scroll(extra: CGFloat) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                content()
                VStack(spacing: 10) { actions() }
                    .padding(.top, 24)
            }
            .padding(.horizontal, UpdateStyle.sideInset)
            .padding(.top, 8)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .reportsSheetHeight(extra: extra)
        }
        .bounceOnlyWhenNeeded()
    }
}

/// The device: tilted coloured card art 44 pt tall, name and the installed version beside it (.update-device).
struct UpdateDeviceRow: View {
    var name: String
    var color: CardColor?
    var versionLine: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    /// The row is 44 pt tall from the art alone, so a missing (untrusted) version line never changes its height. At
    /// accessibility sizes the art sits on the first line of the text.
    var body: some View {
        HStack(alignment: typeSize.isAccessibilitySize ? .top : .center, spacing: 16) {
            CardArt(color: color, height: 44, tilted: true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).boardFont(16, .bold, relativeTo: .callout)
                if let line = versionLine {
                    Text(line).boardFont(13, relativeTo: .footnote).foregroundColor(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        .padding(.top, 20)
        .padding(.bottom, 22)
        .accessibilityElement(children: .combine)
    }
}

/// The stage's title (24 pt bold, tight) and its one-line caption (14 pt, secondary).
struct UpdateHeading: View {
    var title: String
    var caption: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .boardFont(24, .semibold, relativeTo: .title2)
                .tracking(-0.8)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let caption = caption {
                Text(caption)
                    .boardFont(14, relativeTo: .subheadline)
                    .foregroundColor(BoardColor.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The 5 pt pale-blue bar with the stage name and the percentage under it (.update-phase). Progress that cannot be
/// measured gets the moving indeterminate bar and the stage name only: never a made-up percentage.
struct UpdateProgressBlock: View {
    var label: String
    var fraction: Double?

    var body: some View {
        VStack(spacing: 9) {
            if let fraction = fraction {
                let value = min(1, max(0, fraction.isFinite ? fraction : 0))
                BoardProgressBar(value: value)
                    .accessibilityElement()
                    .accessibilityLabel(label)
                    .accessibilityValue("\(Int((value * 100).rounded(.down))) percent")
                HStack {
                    Text(label)
                    Spacer(minLength: 8)
                    Text("\(Int((value * 100).rounded(.down)))%").monospacedDigit()
                }
                .boardFont(12, relativeTo: .caption)
                .foregroundColor(BoardColor.secondaryText)
                .accessibilityHidden(true)
            } else {
                IndeterminateBar()
                    .accessibilityElement()
                    .accessibilityLabel(label)
                HStack {
                    Text(label)
                    Spacer(minLength: 0)
                }
                .boardFont(12, relativeTo: .caption)
                .foregroundColor(BoardColor.secondaryText)
                .accessibilityHidden(true)
            }
        }
        .padding(.top, 25)
        .padding(.bottom, 6)
    }
}

/// The one important note while installing.
struct UpdateCallout: View {
    var text: String

    var body: some View {
        Text(text)
            .boardFont(13, relativeTo: .footnote)
            .foregroundColor(BoardColor.secondaryText)
            .lineSpacing(3.5)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 13)
            .padding(.horizontal, 15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(BoardColor.callout)
            .clipShape(RoundedRectangle(cornerRadius: UpdateStyle.calloutRadius, style: .continuous))
            .padding(.top, 17)
    }
}

/// The finished state's green check.
struct UpdateDoneMark: View {
    var body: some View {
        Image(systemName: "checkmark.circle")
            .font(.system(size: UpdateStyle.checkSize, weight: .regular))
            .foregroundColor(BoardColor.success)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
            .accessibilityHidden(true)
    }
}
