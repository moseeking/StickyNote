import SwiftUI

/// The outer arm tucks behind the top sheet. Its two returning bends catch
/// the light separately so the open end reads even at the smallest deck scale.
struct DeckPaperclip {
    let scale: CGFloat
    let highContrast: Bool

    func drawRearArm(in context: GraphicsContext) {
        var arm = Path()
        arm.move(to: CGPoint(x: -7, y: 15))
        arm.addLine(to: CGPoint(x: -7, y: -3))
        stroke(arm, in: context)
    }

    func drawLoop(in context: GraphicsContext) {
        var wire = Path()
        wire.move(to: CGPoint(x: -7, y: -3))
        wire.addCurve(to: CGPoint(x: 7, y: -3),
                      control1: CGPoint(x: -7, y: -12), control2: CGPoint(x: 7, y: -12))
        wire.addLine(to: CGPoint(x: 7, y: 18))
        wire.addCurve(to: CGPoint(x: -3.3, y: 18),
                      control1: CGPoint(x: 7, y: 25), control2: CGPoint(x: -3.3, y: 25))
        wire.addLine(to: CGPoint(x: -3.3, y: -2))
        wire.addCurve(to: CGPoint(x: 3.3, y: -2),
                      control1: CGPoint(x: -3.3, y: -6.6), control2: CGPoint(x: 3.3, y: -6.6))
        wire.addLine(to: CGPoint(x: 3.3, y: 13))

        stroke(wire, in: context)
    }

    private func stroke(_ wire: Path, in context: GraphicsContext) {
        var metal = context
        metal.translateBy(x: 12.5, y: 0)
        metal.rotate(by: .degrees(8))

        let steel = Color(red: 0.61, green: 0.69, blue: 0.79)
        let edge = highContrast ? Color.black : Color(red: 0.17, green: 0.21, blue: 0.28)
        var contact = metal
        contact.addFilter(.shadow(color: .black.opacity(0.45), radius: 1.15 * scale,
                                  x: 0.5 * scale, y: 1.1 * scale))
        contact.stroke(wire, with: .color(edge), style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
        let sheen = Gradient(colors: [steel, .white, steel, edge, steel, .white, steel])
        metal.stroke(wire, with: .linearGradient(sheen, startPoint: CGPoint(x: 0, y: -10),
                                                  endPoint: CGPoint(x: 7, y: 24)),
                     style: StrokeStyle(lineWidth: 1.7, lineCap: .round))
        metal.translateBy(x: -0.34, y: -0.34)
        metal.stroke(wire, with: .color(.white.opacity(0.95)), style: StrokeStyle(lineWidth: 0.6, lineCap: .round))
    }
}
