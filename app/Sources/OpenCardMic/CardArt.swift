import SwiftUI

/// Original vector illustration of the recording card, one PDF per body color in the asset catalog (vector data kept);
/// the neutral graphite one when the color is unknown. Purely decorative. The art is portrait, 240 x 378. The layout box is exactly the nominal height and its proportional width: the turn and the
/// light shadow overflow it without taking layout space.
struct CardArt: View {
    var color: CardColor?
    var height: CGFloat = 44
    /// The card as in the board: turned slightly, with a soft shadow for depth. Off for small list thumbnails.
    var tilted: Bool = false
    /// The turn in degrees when tilted: -6 in compact identities, -7 in the setup sheet.
    var tilt: Double = -6

    static func assetName(_ color: CardColor?) -> String {
        switch color {
        case .black: return "RecorderBlack"
        case .silver: return "RecorderSilver"
        case .orange: return "RecorderOrange"
        case nil: return "RecorderNeutral"
        }
    }

    var body: some View {
        Image(CardArt.assetName(color))
            .resizable()
            .aspectRatio(240.0 / 378.0, contentMode: .fit)
            .frame(height: height)
            .rotationEffect(.degrees(tilted ? tilt : 0))
            .shadow(color: .black.opacity(tilted ? 0.15 : 0), radius: tilted ? 3.5 : 0, x: 1, y: 2)
            .accessibilityHidden(true)
    }
}
