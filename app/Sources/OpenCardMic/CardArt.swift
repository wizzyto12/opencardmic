import SwiftUI

/// Original vector illustration of the recording card (portrait, 240 x 378 design units), drawn from a 22-color palette per
/// body color; neutral graphite when the color is unknown. Purely decorative.
struct CardArt: View {
    var color: CardColor?
    var height: CGFloat = 44

    private static let neutral: [UInt32] = [0xBCC1C5, 0xA1A8AE, 0x848D95, 0xE0E5E9, 0x68717A, 0xBAC2C8, 0x5A646E, 0xD9DFE4, 0xA6AFB7, 0x8B959F, 0xC0C9D1, 0xFFFFFF, 0xFFFFFF, 0x626C75, 0xFACE, 0x717D87, 0xE2E8ED, 0x63717D, 0x66747F, 0xE1E8ED, 0xE1E5E8, 0x5D6872]
    private static let palettes: [CardColor: [UInt32]] = [
        .black: [0xB5B0BC, 0x96909E, 0x716C79, 0xE1DCE5, 0x57535E, 0xB2ACBA, 0x403D47, 0xE4DFE8, 0x9A94A3, 0x77717F, 0xCBC5D2, 0xFFFFFF, 0xFFFFFF, 0x45414B, 0xFACE, 0x4D4855, 0xE5E0EB, 0x57515E, 0x4E4856, 0xEEE8F3, 0xFCFCFA, 0x3B3642],
        .silver: [0xF8F8F6, 0xECECEA, 0xD0D1D1, 0xFFFFFF, 0x777A7B, 0xECEEEE, 0x727576, 0xFFFFFF, 0xDDDDDA, 0xB6B8B8, 0xF4F5F2, 0xFFFFFF, 0xFFFFFF, 0x8E9293, 0xFACE, 0xA8ABAA, 0xFFFFFF, 0x8C8F90, 0x979B9B, 0xFFFFFF, 0xFFFFFF, 0xC0C2C1],
        .orange: [0xFFC38B, 0xF3AE74, 0xE99A61, 0xFFE2BD, 0x92532F, 0xF9BD88, 0x97512D, 0xFFE0A9, 0xEDA469, 0xC57842, 0xFFD3A1, 0xFFFFFF, 0xFFFFFF, 0xA8623B, 0xFACE, 0xB87747, 0xFFE0B9, 0xAD693B, 0xA25C30, 0xFFE4BA, 0xFFFFEC, 0x9B552E]
    ]

    private var palette: [UInt32] { return color.flatMap { CardArt.palettes[$0] } ?? CardArt.neutral }

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width / 240, size.height / 378)
            ctx.translateBy(x: (size.width - 240 * s) / 2, y: (size.height - 378 * s) / 2)
            ctx.scaleBy(x: s, y: s)
            draw(&ctx)
        }
        .frame(width: height * 240 / 378, height: height)
        .accessibilityHidden(true)
    }

    private func c(_ i: Int, _ opacity: Double = 1) -> Color {
        let v = palette[i]
        return Color(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255).opacity(opacity)
    }

    private func gradient(_ stops: [(Int, Double)], in rect: CGRect, from: CGPoint, to: CGPoint) -> GraphicsContext.Shading {
        return .linearGradient(Gradient(stops: stops.map { Gradient.Stop(color: c($0.0), location: $0.1) }),
                               startPoint: CGPoint(x: rect.minX + from.x * rect.width, y: rect.minY + from.y * rect.height),
                               endPoint: CGPoint(x: rect.minX + to.x * rect.width, y: rect.minY + to.y * rect.height))
    }

    private func draw(_ ctx: inout GraphicsContext) {
        let body = CGRect(x: 5, y: 5, width: 229, height: 363)
        ctx.fill(Path(roundedRect: CGRect(x: 7, y: 9, width: 228, height: 363), cornerRadius: 18), with: .color(c(13)))
        ctx.fill(Path(roundedRect: body, cornerRadius: 18),
                 with: gradient([(3, 0), (4, 0.22), (5, 0.58), (6, 1)], in: body, from: CGPoint(x: 0, y: 0), to: CGPoint(x: 1, y: 0.7)))
        let face = CGRect(x: 7.5, y: 7.5, width: 224, height: 358)
        let facePath = Path(roundedRect: face, cornerRadius: 15.5)
        ctx.fill(facePath, with: gradient([(0, 0), (1, 0.38), (2, 1)], in: face, from: CGPoint(x: 0, y: 0), to: CGPoint(x: 1, y: 1)))
        ctx.stroke(facePath, with: .color(c(15)), lineWidth: 0.8)
        let shine = CGRect(x: 9, y: 9, width: 221, height: 355)
        let shinePath = Path(roundedRect: shine, cornerRadius: 14)
        ctx.fill(shinePath, with: .linearGradient(Gradient(stops: [.init(color: .white.opacity(0.16), location: 0), .init(color: .white.opacity(0), location: 0.55)]),
                                                   startPoint: CGPoint(x: shine.minX, y: shine.minY),
                                                   endPoint: CGPoint(x: shine.minX + 0.8 * shine.width, y: shine.maxY)))
        ctx.stroke(shinePath, with: .color(c(16, 0.4)), lineWidth: 0.7)
        var ticks = Path()
        for x in [25.0, 33, 41] { ticks.move(to: CGPoint(x: x, y: 7)); ticks.addLine(to: CGPoint(x: x + 3, y: 7)) }
        ctx.stroke(ticks, with: .color(c(17)), style: StrokeStyle(lineWidth: 1.7, lineCap: .round))
        let button = CGRect(x: 192, y: 25, width: 30, height: 30)
        let buttonPath = Path(roundedRect: button, cornerRadius: 6)
        ctx.fill(buttonPath, with: gradient([(7, 0), (8, 0.43), (9, 0.54), (10, 1)], in: button, from: CGPoint(x: 0, y: 0), to: CGPoint(x: 1, y: 1)))
        ctx.stroke(buttonPath, with: .color(c(18)), lineWidth: 1)
        ctx.stroke(Path(roundedRect: CGRect(x: 194, y: 27, width: 26, height: 26), cornerRadius: 4.3), with: .color(c(19, 0.45)), lineWidth: 0.65)
        ctx.fill(Path(ellipseIn: CGRect(x: 179.4, y: 36.4, width: 3.2, height: 3.2)), with: .color(c(20)))
        var line = Path()
        line.move(to: CGPoint(x: 26, y: 364))
        line.addLine(to: CGPoint(x: 214, y: 364))
        ctx.stroke(line, with: .color(c(21, 0.45)), lineWidth: 0.8)
    }
}
