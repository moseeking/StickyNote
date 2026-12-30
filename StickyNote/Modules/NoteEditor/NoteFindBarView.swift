import SwiftUI

/// Cut-paper inline `⌘F` search slip tucked neatly under the sticky note's adhesive strip.
struct NoteFindBarView: View {
    @Binding var query: String
    let matchCount: Int
    let activeMatchIndex: Int
    let tokens: ThemeSurfaceTokens
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onClose: () -> Void

    @FocusState private var isFieldFocused: Bool

    var body: some View {
        HStack(spacing: 2) {
            TextField("查找内容…", text: $query)
                .textFieldStyle(.plain)
                .font(AppTypography.control)
                .foregroundStyle(tokens.primaryText.swiftUIColor)
                .frame(minWidth: 36)
                .focused($isFieldFocused)
                .onSubmit(onNext)
                .onExitCommand(perform: onClose)

            if !query.isEmpty {
                Text("\(min(activeMatchIndex + 1, matchCount))/\(matchCount)")
                    .font(AppTypography.metadata)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(tokens.secondaryText.swiftUIColor)
                    .layoutPriority(1)
            }

            EditorToolbarIconButton(
                title: localized("上一个匹配"),
                systemImage: "chevron.up",
                tokens: tokens,
                isDisabled: matchCount == 0,
                help: localized("上一个匹配"),
                action: onPrevious
            )

            EditorToolbarIconButton(
                title: localized("下一个匹配"),
                systemImage: "chevron.down",
                tokens: tokens,
                isDisabled: matchCount == 0,
                help: localized("下一个匹配"),
                action: onNext
            )

            EditorToolbarIconButton(
                title: localized("关闭查找"),
                systemImage: "xmark",
                tokens: tokens,
                help: localized("关闭查找条"),
                action: onClose
            )
        }
        .padding(.leading, 8)
        .padding(.trailing, 3)
        .padding(.vertical, 5)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.white.opacity(0.32))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(tokens.primaryText.swiftUIColor.opacity(0.16), lineWidth: 0.7)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 4)
        .onExitCommand(perform: onClose)
        .onAppear {
            isFieldFocused = true
        }
    }
}
