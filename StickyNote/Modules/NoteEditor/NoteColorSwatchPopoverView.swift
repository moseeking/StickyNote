import SwiftUI

/// Tactile popover presenting 6 miniature cut-paper Post-it colour swatches with adhesive top strips.
struct NoteColorSwatchPopoverView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(ThemeManager.self) private var themeManager
    @Environment(\.deckPaperScheme) private var deckPaperScheme
    @Environment(\.colorScheme) private var colorScheme

    let selectedColor: NoteColor
    let onSelectColor: (NoteColor) -> Void

    @State private var hovered: NoteColor?

    private static let organicTilts: [Double] = [-3.0, 2.0, -1.5, 2.5, -2.0, 1.5]

    var body: some View {
        HStack(spacing: 8) {
            ForEach(NoteColor.allCases.enumerated(), id: \.element.id) { index, color in
                let swatchTokens = themeManager.deckPaper(for: color, scheme: deckPaperScheme ?? colorScheme)
                let isSelected = color == selectedColor
                let raised = hovered == color && !reduceMotion
                let tilt = isSelected || raised ? 0 : Self.organicTilts[index % Self.organicTilts.count]

                Button {
                    onSelectColor(color)
                } label: {
                    ZStack {
                        VStack(spacing: 0) {
                            Rectangle()
                                .fill(swatchTokens.headerFill.swiftUIColor)
                                .frame(height: 6)
                            Rectangle()
                                .fill(swatchTokens.surfaceFill.swiftUIColor)
                        }
                        .frame(width: 24, height: 24)
                        .clipShape(.rect(cornerRadius: 2.5, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                .strokeBorder(
                                    isSelected
                                        ? swatchTokens.accent.swiftUIColor
                                        : swatchTokens.border.swiftUIColor,
                                    lineWidth: isSelected ? 1.75 : 1
                                )
                        }
                        .shadow(color: Color.black.opacity(isSelected ? 0.24 : 0.14), radius: isSelected ? 3 : 1.5, x: 0, y: 1.5)

                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.caption2)
                                .bold()
                                .foregroundStyle(swatchTokens.primaryText.swiftUIColor)
                                .offset(y: 2.5)
                        }
                    }
                    .rotationEffect(.degrees(tilt))
                    .offset(y: raised ? -2.5 : 0)
                    .scaleEffect(raised ? 1.08 : 1)
                    .animation(reduceMotion ? nil : PaperMotion.lift, value: raised)
                    .frame(width: 30, height: 32)
                    .contentShape(.rect)
                }
                .buttonStyle(StickyTactileButtonStyle())
                .onHover { inside in
                    if inside { hovered = color }
                    else if hovered == color { hovered = nil }
                }
                .accessibilityLabel("切换为\(color.displayName)")
                .help(color.displayName)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
