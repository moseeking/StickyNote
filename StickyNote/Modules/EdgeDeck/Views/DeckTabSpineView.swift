import SwiftUI

/// Move the title clear before the needle approaches. Reversing the same
/// progress keeps the space reserved until the pin has been pulled free.
struct DeckTabSpineView: View, Animatable {
    let title: String
    let tokens: ThemeSurfaceTokens
    let edge: DeckEdge
    let scale: CGFloat
    var pinProgress: CGFloat
    let isFullyExposed: Bool

    var animatableData: CGFloat {
        get { pinProgress }
        set { pinProgress = newValue }
    }

    nonisolated static func pinSize(_ scale: CGFloat) -> CGFloat { max(12, 15 * scale) }

    var body: some View {
        let type = AppTypography.Deck(scale: scale)
        let pinSize = Self.pinSize(scale)
        let clearance = DeckFoldLayout.fade(pinProgress, from: 0, to: 0.25)
        let insertion = max(0, (pinProgress - 0.25) / 0.75)
        let pin = PaperPin(size: pinSize, insertion: insertion, isHorizontalTitle: edge == .bottom)
        Group {
            if edge == .bottom {
                Text(title)
                    .font(.system(size: type.spineSize, weight: .medium))
                    .foregroundStyle(tokens.primaryText.swiftUIColor)
                    .lineLimit(1)
                    .padding(.leading, (pinSize + 5 * scale) * clearance)
                    .overlay(alignment: .leading) { pin }
                    .padding(.horizontal, 9 * scale)
                    .frame(maxWidth: isFullyExposed ? .infinity : DeckGeometry.bottomTabStep * scale, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let available = isFullyExposed ? type.fullSpineSlots : type.spineSlots
                let length = (isFullyExposed ? DeckGeometry.sheetHeight : DeckGeometry.tabStep) * scale
                let inset = 5 * scale + (pinSize + scale) * clearance
                let slots = min(available, max(1, Int((length - inset) / type.spinePitch)))
                VerticalNoteTitleView(
                    title: title,
                    textColor: tokens.secondaryText.swiftUIColor,
                    maxCharacters: slots,
                    edge: edge,
                    size: type.spineSize,
                    pitch: type.spinePitch
                )
                .frame(height: type.spinePitch * CGFloat(slots), alignment: .top)
                .padding(.top, inset)
                .overlay(alignment: .top) { pin.padding(.top, 3 * scale) }
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
    }
}
