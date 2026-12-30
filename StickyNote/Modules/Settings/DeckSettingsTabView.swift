import SwiftUI

struct DeckSettingsTabView: View {
    @Environment(AppSettings.self) private var appSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var settings = appSettings
        let bottom = settings.deckEdge == .bottom
        let positionLabel = bottom ? localized("左右位置") : localized("上下位置")

        VStack(alignment: .leading, spacing: 16) {
            SettingsSectionCardView {
                HStack(spacing: 10) {
                    ForEach(DeckEdge.allCases) { edge in
                        let selected = settings.deckEdge == edge
                        Button {
                            settings.deckEdge = edge
                        } label: {
                            VStack(spacing: 8) {
                                DockPreview(edge: edge, position: selected ? settings.deckPosition : 0.5)
                                Text(edge.displayName)
                                    .font(AppTypography.detail.weight(selected ? .semibold : .regular))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(selected ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.035),
                                        in: .rect(cornerRadius: 11))
                            .overlay {
                                if selected {
                                    RoundedRectangle(cornerRadius: 11)
                                        .strokeBorder(Color.accentColor, lineWidth: 1.5)
                                }
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(StickyTactileButtonStyle())
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .animation(reduceMotion ? nil : PaperMotion.hover, value: settings.deckEdge)

                HStack(spacing: 12) {
                    Text(positionLabel)
                    Slider(value: $settings.deckPosition, in: 0...1) {
                        Text(positionLabel)
                    } minimumValueLabel: {
                        Text(bottom ? localized("左") : localized("上"))
                    } maximumValueLabel: {
                        Text(bottom ? localized("右") : localized("下"))
                    }
                    .labelsHidden()
                    Button("居中") { settings.deckPosition = 0.5 }
                        .disabled(settings.deckPosition == 0.5)
                }
            }

            SettingsSectionCardView {
                SettingsRow(localized("鼠标移开时")) {
                    Picker("鼠标移开时", selection: $settings.deckRestStyle) {
                        ForEach(DeckRestStyle.allCases) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Divider()
                SettingsRow(localized("默认最多显示")) {
                    Picker("默认显示的便签上限", selection: $settings.deckTabLimit) {
                        ForEach(AppSettings.deckTabLimitRange, id: \.self) { count in
                            Text("\(count) 张").tag(count)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Divider()
                SettingsRow(localized("全屏时也显示便签")) {
                    Toggle("全屏时也显示便签", isOn: $settings.showOverFullScreenApps)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
            }
        }
    }
}

private struct DockPreview: View {
    @Environment(ThemeManager.self) private var theme
    @Environment(\.colorScheme) private var scheme
    let edge: DeckEdge
    let position: Double

    var body: some View {
        let bottom = edge == .bottom
        let layout = bottom ? AnyLayout(HStackLayout(spacing: 1)) : AnyLayout(VStackLayout(spacing: 1))
        let screen = RoundedRectangle(cornerRadius: 6)
        layout {
            ForEach([NoteColor.yellow, .mint, .rose]) { color in
                RoundedRectangle(cornerRadius: 2)
                    .fill(theme.deckPaper(for: color, scheme: scheme).headerFill.swiftUIColor)
                    .frame(width: bottom ? 11 : 12, height: bottom ? 10 : 8)
            }
        }
        .offset(x: bottom ? (position - 0.5) * 35 : edge == .left ? -3 : 3,
                y: bottom ? 2 : (position - 0.5) * 14)
        .frame(width: 78, height: 48, alignment: bottom ? .bottom : edge == .left ? .leading : .trailing)
        .background(scheme == .dark ? Color(white: 0.14) : .white)
        .clipShape(screen)
        .overlay { screen.strokeBorder(.primary.opacity(0.32), lineWidth: 1.5) }
        .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
        .accessibilityHidden(true)
    }
}
