import SwiftUI

/// Pieces of the Device Update surface, sized from the approved board (390 pt wide phone, CSS px = pt).
enum UpdateStyle {
    /// Horizontal padding of the sheet body (.sheet-body 24).
    static let sideInset: CGFloat = 24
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
/// content left-aligned on a 24 pt inset. Pushed into Settings it is the scroll content under that stack's bar.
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
                GeometryReader { proxy in
                    scroll(extra: proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom)
                }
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

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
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
                .boardFont(24, .bold, relativeTo: .title2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let caption = caption {
                Text(caption)
                    .boardFont(14, relativeTo: .subheadline)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Determinate bar (native ProgressView) with the stage name and the percentage under it (.update-phase).
struct UpdateProgressBlock: View {
    var label: String
    var fraction: Double?

    var body: some View {
        VStack(spacing: 9) {
            if let fraction = fraction {
                let value = min(1, max(0, fraction.isFinite ? fraction : 0))
                ProgressView(value: value)
                    .accessibilityLabel(label)
                    .accessibilityValue("\(Int((value * 100).rounded(.down))) percent")
                HStack {
                    Text(label)
                    Spacer(minLength: 8)
                    Text("\(Int((value * 100).rounded(.down)))%").monospacedDigit()
                }
                .boardFont(12, relativeTo: .caption)
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
            } else {
                // No measured progress: a full bar would read as "done".
                ProgressView().progressViewStyle(.linear).accessibilityLabel(label)
                HStack {
                    Text(label)
                    Spacer(minLength: 0)
                }
                .boardFont(12, relativeTo: .caption)
                .foregroundColor(.secondary)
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
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 13)
            .padding(.horizontal, 15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .systemGray5))
            .clipShape(RoundedRectangle(cornerRadius: UpdateStyle.calloutRadius, style: .continuous))
            .padding(.top, 17)
    }
}

/// The finished state's green check.
struct UpdateDoneMark: View {
    var body: some View {
        Image(systemName: "checkmark.circle")
            .font(.system(size: UpdateStyle.checkSize, weight: .regular))
            .foregroundColor(.green)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
            .accessibilityHidden(true)
    }
}
