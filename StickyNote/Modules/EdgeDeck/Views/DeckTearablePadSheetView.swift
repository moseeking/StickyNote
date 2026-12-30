import SwiftUI

/// The cutout reveals the second sheet as the corner rolls back.
struct DeckTearablePadSheetView: View {
    let tokens: ThemeSurfaceTokens
    let scale: CGFloat
    let cornerRadius: CGFloat
    let peelSize: CGFloat
    let isHovered: Bool
    let isPeeling: Bool

    var body: some View {
        let sheet = StickyPadDogEarSheetShape(peelSize: peelSize, cornerRadius: cornerRadius)
        let flap = StickyPadDogEarFlapShape(peelSize: peelSize)
        ZStack {
            ZStack {
                tokens.headerFill.swiftUIColor
                PaperFiberTextureView().opacity(0.5)
                Image(systemName: "plus")
                    .font(.system(size: max(11, 14 * scale), weight: .semibold))
                    .foregroundStyle(tokens.primaryText.swiftUIColor)
                    .scaleEffect(isHovered && !isPeeling ? 1.09 : 1)
                    .opacity(isPeeling ? 0 : (isHovered ? 1 : 0.85))
                    .animation(.easeOut(duration: 0.085), value: isPeeling)
            }
            .clipShape(sheet)
            .overlay { sheet.stroke(.white.opacity(0.64), lineWidth: 0.85) }
            .deckShadow(color: .black.opacity(0.22), radius: isHovered ? 3 : 1.4, y: 1.5 * scale)

            flap.fill(tokens.surfaceFill.swiftUIColor)
                .overlay { flap.fill(.white.opacity(0.45)) }
                .overlay { flap.stroke(tokens.border.swiftUIColor, lineWidth: 0.6) }
                .deckShadow(color: .black.opacity(0.22), radius: isPeeling ? 3 : 1, x: -scale, y: -scale)
        }
    }
}
