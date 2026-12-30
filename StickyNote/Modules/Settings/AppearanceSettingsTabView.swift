import SwiftUI

struct AppearanceSettingsTabView: View {
    @Environment(ThemeManager.self) private var theme
    @Environment(AppSettings.self) private var appSettings
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var previewColor: NoteColor = .yellow

    var body: some View {
        @Bindable var settings = appSettings

        VStack(alignment: .leading, spacing: 18) {
            SettingsSectionCardView {
                sample
                    .frame(maxWidth: .infinity, minHeight: 142)
                    .accessibilityHidden(true)
                HStack(spacing: 10) {
                    Text("纸色预览")
                    Text(previewColor.displayName)
                        .font(AppTypography.detail)
                        .foregroundStyle(.secondary)
                    Spacer()
                    ForEach(NoteColor.allCases) { color in
                        swatch(color)
                    }
                }
                Divider()
                HStack(spacing: 16) {
                    Text("贴边便签大小")
                    Slider(value: $settings.deckScale, in: 0.7...1.8, step: 0.05) {
                        Text("贴边便签大小")
                    }
                    .labelsHidden()
                    Text(settings.deckScale, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                        .frame(width: 50, alignment: .trailing)
                }
            }

            SettingsSectionCardView {
                HStack(spacing: 16) {
                    Text("正文字号")
                    Slider(value: $settings.editorFontSize, in: 11...24, step: 1) {
                        Text("正文字号")
                    }
                    .labelsHidden()
                    Text("\(Int(settings.editorFontSize))\u{00A0}pt")
                        .monospacedDigit()
                        .frame(width: 50, alignment: .trailing)
                }
                Divider()
                Text("周六 10:30，在公园门口见。")
                    .font(.system(size: settings.editorFontSize))
                    .frame(minHeight: 32, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var sample: some View {
        // Keep the entire range visible in a fixed-height preview.
        let scale = appSettings.deckScale
        let type = AppTypography.Deck(scale: scale)
        let paper = theme.deckPaper(for: previewColor, scheme: scheme)
        let edge = appSettings.deckEdge
        let title = localized("漫步")
        return DeckPaperSheet(tokens: paper, title: title, edge: edge, scale: scale,
                              isPinned: true, isFullyExposed: edge == .bottom) {
            VStack(alignment: .leading, spacing: type.summarySpacing) {
                if edge != .bottom { Text(title).font(type.titleFont) }
                ForEach([localized("带上相机和胶卷"), localized("去河边拍日落")], id: \.self) { item in
                    Text(verbatim: "– " + item)
                        .font(type.summaryFont)
                        .foregroundStyle(paper.secondaryText.swiftUIColor)
                }
            }
            .lineLimit(1)
            .foregroundStyle(paper.primaryText.swiftUIColor)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(width: 126 + 100 * scale, height: 46 + 52 * scale)
        .shadow(color: .black.opacity(scheme == .dark ? 0.25 : 0.12), radius: 5, y: 3)
    }

    private func swatch(_ color: NoteColor) -> some View {
        let paper = theme.deckPaper(for: color, scheme: scheme)
        let selected = previewColor == color
        return Button {
            previewColor = color
        } label: {
            Circle()
                .fill(paper.headerFill.swiftUIColor)
                .overlay { Circle().strokeBorder(.black.opacity(0.1)) }
                .overlay {
                    if selected {
                        Image(systemName: "checkmark")
                            .font(AppTypography.detail.bold())
                            .foregroundStyle(paper.primaryText.swiftUIColor)
                    }
                }
                .frame(width: 24, height: 24)
                .scaleEffect(selected ? 1.12 : 1)
                .animation(reduceMotion ? nil : PaperMotion.lift, value: selected)
        }
        .buttonStyle(StickyTactileButtonStyle())
        .help("预览\(color.displayName)，不更改便签颜色")
        .accessibilityLabel("预览\(color.displayName)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
