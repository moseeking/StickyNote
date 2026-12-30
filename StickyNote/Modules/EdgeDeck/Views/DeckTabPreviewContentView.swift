import SwiftUI

/// A short title and a few lines of the note, anchored beside the perforation.
struct DeckTabPreviewContentView: View {
    let note: WorkspaceNote
    let tokens: ThemeSurfaceTokens
    let scale: Double
    var showsTitle = true

    private var previewText: String {
        if note.isLocked { return localized("已加锁备忘录") }
        let text = note.displaySnippet
        return text.isEmpty ? localized("点击开始记录…") : AppTypography.previewText(text)
    }

    var body: some View {
        let type = AppTypography.Deck(scale: scale)
        VStack(alignment: .leading, spacing: 4 * scale) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if note.isLocked {
                    Image(systemName: "lock.fill")
                }
                if showsTitle {
                    Text(AppTypography.previewText(note.displayTitle)).lineLimit(2)
                }
            }
            .font(type.titleFont)
            .foregroundStyle(tokens.primaryText.swiftUIColor)
            .layoutPriority(1)

            Text(previewText)
                .font(type.summaryFont)
                .foregroundStyle(tokens.secondaryText.swiftUIColor)
                .lineSpacing(type.summarySpacing)
                .lineLimit(type.summaryLines)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 9 * scale)
        .padding(.vertical, (showsTitle ? 10 : 7) * scale)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
