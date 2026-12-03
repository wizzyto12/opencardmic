import SwiftUI

/// Original vector illustration of the recording card, one PDF per body color in the asset catalog (vector data kept);
/// the neutral graphite one when the color is unknown. Purely decorative. The art is portrait, 240 x 378.
struct CardArt: View {
    var color: CardColor?
    var height: CGFloat = 44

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
            .accessibilityHidden(true)
    }
}
