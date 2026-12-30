import SwiftUI

extension EnvironmentValues {
    @Entry var editorIconWidth: CGFloat = 26
}

/// Tactile paper-stamp utility icon button with rounded hover feedback and spring press inertia.
struct EditorToolbarIconButton: View {
    static let size: CGFloat = 26

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.editorIconWidth) private var iconWidth
    @Environment(\.colorScheme) private var colorScheme

    let title: String
    let systemImage: String
    let tokens: ThemeSurfaceTokens
    var isActive = false
    var isDestructive = false
    var isDisabled = false
    let help: String
    let action: () -> Void

    @State private var isHovered = false

    private var isActiveHover: Bool {
        isHovered && !isDisabled
    }

    private var iconColor: Color {
        if isDestructive && isActiveHover {
            return .red
        }
        if isActive {
            return tokens.accent.swiftUIColor
        }
        return isActiveHover ? tokens.primaryText.swiftUIColor : tokens.secondaryText.swiftUIColor
    }

    var body: some View {
        let isDark = colorScheme == .dark

        Button(role: isDestructive ? .destructive : nil, action: action) {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .symbolRenderingMode(.monochrome)
                .font(.callout)
                .bold(isActive)
                .foregroundStyle(iconColor)
                .scaleEffect(isActiveHover && !reduceMotion ? 1.07 : 1)
                .frame(width: iconWidth, height: Self.size)
                .background {
                    if isActiveHover {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.08))
                    } else if isActive {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06))
                    }
                }
                .contentShape(.rect(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(StickyTactileButtonStyle())
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1.0)
        .help(help)
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : PaperMotion.hover) {
                isHovered = isDisabled ? false : hovering
            }
        }
        .onChange(of: isDisabled) { _, disabled in
            if disabled {
                isHovered = false
            }
        }
    }
}
